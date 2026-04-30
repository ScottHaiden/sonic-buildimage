// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.

package main

import (
	"context"
	"fmt"
	"io"

	"log/slog"

	bpb "github.com/openconfig/bootz/proto/bootz"
	"google.golang.org/grpc"
)

// sendReportStatus sends a status report to the Bootz server over the established stream
// and waits for a server acknowledgment.
// It returns an error if the send fails or if the server fails to acknowledge (ACK) the report.
func sendReportStatus(
	stream bpb.Bootstrap_BootstrapStreamClient,
	chassis *bpb.ChassisDescriptor,
	status bpb.ReportStatusRequest_BootstrapStatus,
	msg string,
	cardStatus bpb.ControlCardState_ControlCardStatus,
) error {

	// Build the status request
	statusReq := &bpb.ReportStatusRequest{
		Status:        status,
		StatusMessage: msg,
	}

	// Map chassis control cards to their current states
	states := make([]*bpb.ControlCardState, 0, len(chassis.GetControlCards()))
	for _, card := range chassis.GetControlCards() {
		states = append(states, &bpb.ControlCardState{
			Status:       cardStatus,
			SerialNumber: card.GetSerialNumber(),
		})
	}
	statusReq.States = states

	// Prepare the card attributes
	cardAttrs := make([]any, 0, len(states)+1)
	cardAttrs = append(cardAttrs, "count", len(states)) // Ensures the group isn't empty

	for _, s := range states {
		cardAttrs = append(cardAttrs, slog.Group("card",
			"serial", s.GetSerialNumber(),
			"status", s.GetStatus().String(),
		))
	}

	// keep local record for correlation purposes
	slog.Info("sending status report to server",
		"status", status.String(),
		"message", msg,
		slog.Group("cards", cardAttrs...),
	)

	// Send the report via the bidirectional stream
	err := stream.Send(&bpb.BootstrapStreamRequest{
		Type: &bpb.BootstrapStreamRequest_ReportStatusRequest{
			ReportStatusRequest: statusReq,
		},
	})
	if err != nil {
		return fmt.Errorf("failed to send status report (status=%v, msg=%s): %w", status, msg, err)
	}

	// Wait for server ACK (synchronous check)
	resp, err := stream.Recv()
	if err != nil {
		return fmt.Errorf("failed to receive status report ACK: %w", err)
	}
	if resp.GetReportStatusResponse() == nil {
		return fmt.Errorf("server sent unexpected response type; expected ReportStatusResponse")
	}

	// log the card details handling case if none are present
	slog.Info("status report acknowledged",
		"message", msg,
		slog.Group("cards", cardAttrs...),
	)

	return nil
}

// ReportInfoStatus is a helper function that sends an informational status
// message to the Bootz server.
//
// It uses BOOTSTRAP_STATUS_UNSPECIFIED and CONTROL_CARD_STATUS_UNINITIALIZED
// as defaults, making it suitable for progress updates that do not
// signify a final success or failure state.
func (ctx *BootzContext) ReportInfoStatus(format string, args ...any) error {
	msg := format
	if len(args) > 0 {
		msg = fmt.Sprintf(format, args...)
	}
	return sendReportStatus(
		ctx.stream,
		ctx.chassis,
		bpb.ReportStatusRequest_BOOTSTRAP_STATUS_UNSPECIFIED,
		msg,
		bpb.ControlCardState_CONTROL_CARD_STATUS_NOT_INITIALIZED,
	)
}

// ReportFailureStatus is a helper function that sends a failure status
// message to the Bootz server.
//
// It uses BOOTSTRAP_STATUS_UNSPECIFIED and CONTROL_CARD_STATUS_UNINITIALIZED
func (ctx *BootzContext) ReportFailureStatus(msg string) error {
	return sendReportStatus(
		ctx.stream,
		ctx.chassis,
		bpb.ReportStatusRequest_BOOTSTRAP_STATUS_FAILURE,
		msg,
		bpb.ControlCardState_CONTROL_CARD_STATUS_NOT_INITIALIZED,
	)
}

// ReportFinalStatus sends a final status report to the Bootz server indicating successful
// device provisioning.
// It sends a success notification, signaling that all artifacts have been validated,
// the intended-image has been installed, and the configuration has been successfully applied.
// This serves as confirmation that Bootz has completed it's provisioning tasks on the device.
func (bc *BootzContext) ReportFinalStatus() error {
	return sendReportStatus(
		bc.stream,
		bc.chassis,
		bpb.ReportStatusRequest_BOOTSTRAP_STATUS_SUCCESS,
		"Provisioning complete; device initialized",
		bpb.ControlCardState_CONTROL_CARD_STATUS_INITIALIZED,
	)
}

// sendReportStream handles the streaming reporting workflow
func sendReportStream(
	ctx context.Context,
	cfg *Config,
	c bpb.BootstrapClient,
	req *bpb.ReportStatusRequest,
) (bpb.Bootstrap_BootstrapStreamClient, error) {

	// Resolve the IDevID using either simulated IDevId certs or actual
	idevidPriv, idevidPub, err := ResolveIDevID(cfg.IdevidCertFile, cfg.IdevidKeyFile)
	if err != nil {
		return nil, fmt.Errorf("resolve idevid: %w", err)
	}

	// Prepare the Identity
	req.Identity = &bpb.Identity{
		Type: &bpb.Identity_IdevidCert{IdevidCert: string(idevidPub)},
	}

	// Construct the wrapper report message
	reportReq := &bpb.BootstrapStreamRequest{
		Type: &bpb.BootstrapStreamRequest_ReportStatusRequest{
			ReportStatusRequest: req,
		},
	}

	// Handshake completes the report delivery on the server side
	return AuthenticateStream(ctx, cfg, c, idevidPriv, reportReq)
}

// buildReportStatusRequest constructs the ReportStatusRequest message.
// It includes the status enum, a human-readable message, and the current
// state of the control card(s).
// Note: The Identity field is populated later during the gRPC handshake
// in sendReportStream.
func buildReportStatusRequest(
	status bpb.ReportStatusRequest_BootstrapStatus,
	message string,
	card *bpb.ControlCardState) *bpb.ReportStatusRequest {

	req := &bpb.ReportStatusRequest{
		Status:        status,
		StatusMessage: message,
		// Protos use a slice for "repeated" fields.
		States: []*bpb.ControlCardState{card},
	}

	slog.Info("built report status request",
		"status", req.Status.String(),
		"message", req.StatusMessage,
		"card_sn", card.GetSerialNumber(),
	)

	return req
}

// runReporting handles the simplified flow for sending a single status report.
// It resolves the IDevID, authenticates with the server, and sends the report.
func runReporting(ctx context.Context,
	cfg *Config,
	conn *grpc.ClientConn,
	controlCard *bpb.ControlCardState) error {

	client := bpb.NewBootstrapClient(conn)

	// Determine the status enum based on the --report-status flag
	var status bpb.ReportStatusRequest_BootstrapStatus
	switch cfg.ReportStatus {
	case "complete":
		status = bpb.ReportStatusRequest_BOOTSTRAP_STATUS_SUCCESS
		// Update card status for successful completion
		controlCard.Status = bpb.ControlCardState_CONTROL_CARD_STATUS_INITIALIZED
	case "error":
		status = bpb.ReportStatusRequest_BOOTSTRAP_STATUS_FAILURE
		// Revert/Set card status for errors
		controlCard.Status = bpb.ControlCardState_CONTROL_CARD_STATUS_UNSPECIFIED
	default:
		status = bpb.ReportStatusRequest_BOOTSTRAP_STATUS_UNSPECIFIED
		// Default card status
		controlCard.Status = bpb.ControlCardState_CONTROL_CARD_STATUS_INITIALIZED
	}

	// Build the request
	req := buildReportStatusRequest(status, cfg.ReportMessage, controlCard)

	// Authenticate and send
	stream, err := sendReportStream(ctx, cfg, client, req)
	if err != nil {
		return err
	}

	// Wait for EOF to ensure the server actually processed
	// the stream before we drop the TCP connection.
	if err := stream.CloseSend(); err != nil {
		slog.Warn("failed to close report stream", "err", err)
	}

	_, err = stream.Recv()
	if err != io.EOF {
		slog.Warn("unexpected response after report", "err", err)
	}

	return nil
}

// AttemptReporting attempts to connect and send a status report to a bootz-server
func AttemptReporting(ctx context.Context,
	cfg *Config,
	addr string,
	chassis *bpb.ChassisDescriptor, // not used, but keeps func i/f consistent
	card *bpb.ControlCardState) error {
	conn, err := ConnectToBootz(cfg, addr)
	if err != nil {
		return err
	}
	defer conn.Close() // Ensures closure even if runReporting panics

	return runReporting(ctx, cfg, conn, card)
}
