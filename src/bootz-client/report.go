// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.

package main

import (
	"context"
	"fmt"
	"strings"

	"log/slog"

	bpb "github.com/openconfig/bootz/proto/bootz"
	"google.golang.org/grpc"
)

const (
	// Status levels for report messages
	StatusInfo     = "info"
	StatusError    = "error"
	StatusComplete = "complete"

	// Delimiter for status/message pairs
	StatusDelimiter = ":"
)

const logMsgParamMaxLen = 96

func truncateMsgParam(msg string, maxLen int) string {
	runes := []rune(msg)
	if len(runes) <= maxLen {
		return msg
	}
	return string(runes[:maxLen]) + "..."
}

// buildReportStatusRequest constructs a Bootz-compliant ReportStatusRequest
// from the current chassis and card states.
func buildReportStatusRequest(
	chassis *bpb.ChassisDescriptor,
	status bpb.ReportStatusRequest_BootstrapStatus,
	msg string,
	cardStatus bpb.ControlCardState_ControlCardStatus) *bpb.ReportStatusRequest {

	// Map control cards to the current states
	states := make([]*bpb.ControlCardState, 0, len(chassis.GetControlCards()))
	for _, card := range chassis.GetControlCards() {
		states = append(states, &bpb.ControlCardState{
			Status:       cardStatus,
			SerialNumber: card.GetSerialNumber(),
		})
	}

	return &bpb.ReportStatusRequest{
		Status:        status,
		StatusMessage: msg,
		States:        states,
	}
}

// sendReportStatus sends a status report to the Bootz server over the established
// stream and waits for a server acknowledgment. The stream parameter accepts both
// V0.6 (Bootstrap_BootstrapStreamClient) and V1.0 (Bootstrap_BootstrapStreamV1Client).
func sendReportStatus(stream any, statusReq *bpb.ReportStatusRequest) error {
	cardAttrs := make([]any, 0, len(statusReq.States)+1)
	cardAttrs = append(cardAttrs, "count", len(statusReq.States))
	for _, s := range statusReq.States {
		cardAttrs = append(cardAttrs, slog.Group("card",
			"serial", s.GetSerialNumber(),
			"status", s.GetStatus().String(),
		))
	}

	slog.Info("sending status report to server",
		"status", statusReq.Status.String(),
		"message", truncateMsgParam(statusReq.StatusMessage, logMsgParamMaxLen),
		slog.Group("cards", cardAttrs...),
	)

	var sendErr, recvErr error
	var ackOK bool

	switch s := stream.(type) {
	case bpb.Bootstrap_BootstrapStreamClient:
		sendErr = s.Send(&bpb.BootstrapStreamRequest{
			Type: &bpb.BootstrapStreamRequest_ReportStatusRequest{
				ReportStatusRequest: statusReq,
			},
		})
		if sendErr == nil {
			resp, err := s.Recv()
			recvErr = err
			ackOK = err == nil && resp.GetReportStatusResponse() != nil
		}
	case bpb.Bootstrap_BootstrapStreamV1Client:
		sendErr = s.Send(&bpb.BootstrapStreamRequestV1{
			Type: &bpb.BootstrapStreamRequestV1_ReportStatusRequest{
				ReportStatusRequest: statusReq,
			},
		})
		if sendErr == nil {
			resp, err := s.Recv()
			recvErr = err
			ackOK = err == nil && resp.GetReportStatusResponse() != nil
		}
	default:
		panic(fmt.Sprintf("unexpected stream type %T", stream))
	}

	if sendErr != nil {
		return fmt.Errorf("stream send failed: %w", sendErr)
	}
	if recvErr != nil {
		return fmt.Errorf("failed to receive status report ACK: %w", recvErr)
	}
	if !ackOK {
		return fmt.Errorf("server sent unexpected response type; expected ReportStatusResponse")
	}

	slog.Info("status report acknowledged",
		"message", truncateMsgParam(statusReq.StatusMessage, logMsgParamMaxLen),
		slog.Group("cards", cardAttrs...),
	)

	return nil
}

// activeStream returns the V1 stream if set, otherwise the V0.6 stream.
func (bc *BootzContext) activeStream() any {
	if bc.streamV1 != nil {
		return bc.streamV1
	}
	return bc.stream
}

// ReportInfoStatus is a helper function that sends an informational status
// message to the Bootz server.
//
// It uses BOOTSTRAP_STATUS_UNSPECIFIED and CONTROL_CARD_STATUS_UNINITIALIZED
// as defaults, making it suitable for progress updates that do not
// signify a final success or failure state.
func (bc *BootzContext) ReportInfoStatus(format string, args ...any) error {
	msg := format
	if len(args) > 0 {
		msg = fmt.Sprintf(format, args...)
	}
	req := buildReportStatusRequest(
		bc.chassis,
		bpb.ReportStatusRequest_BOOTSTRAP_STATUS_UNSPECIFIED,
		msg,
		bpb.ControlCardState_CONTROL_CARD_STATUS_NOT_INITIALIZED,
	)
	return sendReportStatus(bc.activeStream(), req)
}

// ReportFailureStatus is a helper function that sends a failure status
// message to the Bootz server.
//
// It uses BOOTSTRAP_STATUS_UNSPECIFIED and CONTROL_CARD_STATUS_UNINITIALIZED
func (bc *BootzContext) ReportFailureStatus(msg string) error {
	req := buildReportStatusRequest(
		bc.chassis,
		bpb.ReportStatusRequest_BOOTSTRAP_STATUS_FAILURE,
		msg,
		bpb.ControlCardState_CONTROL_CARD_STATUS_NOT_INITIALIZED,
	)
	return sendReportStatus(bc.activeStream(), req)
}

// ReportFinalStatus sends a final status report to the Bootz server indicating successful
// device provisioning.
// It sends a success notification, signaling that all artifacts have been validated,
// the intended-image has been installed, and the configuration has been successfully applied.
// This serves as confirmation that Bootz has completed it's provisioning tasks on the device.
func (bc *BootzContext) ReportFinalStatus() error {
	req := buildReportStatusRequest(
		bc.chassis,
		bpb.ReportStatusRequest_BOOTSTRAP_STATUS_SUCCESS,
		"Provisioning complete; device initialized",
		bpb.ControlCardState_CONTROL_CARD_STATUS_INITIALIZED,
	)
	return sendReportStatus(bc.activeStream(), req)
}

// sendReportStream handles the V0.6 streaming reporting workflow.
func sendReportStream(
	ctx context.Context,
	cfg *Config,
	c bpb.BootstrapClient,
	req *bpb.ReportStatusRequest,
) (bpb.Bootstrap_BootstrapStreamClient, error) {

	idevidPriv, idevidPub, err := ResolveIDevID(cfg.IdevidCertFile, cfg.IdevidKeyFile)
	if err != nil {
		return nil, fmt.Errorf("resolve idevid: %w", err)
	}

	req.Identity = &bpb.Identity{
		Type: &bpb.Identity_IdevidCert{IdevidCert: string(idevidPub)},
	}

	reportReq := &bpb.BootstrapStreamRequest{
		Type: &bpb.BootstrapStreamRequest_ReportStatusRequest{
			ReportStatusRequest: req,
		},
	}

	return AuthenticateStream(ctx, cfg, c, idevidPriv, reportReq)
}

// resolveStatus maps a string level to the required Protobuf enums for both
// the Bootstrap report and the Control Card state.
func resolveStatus(level string) (
	bpb.ReportStatusRequest_BootstrapStatus,
	bpb.ControlCardState_ControlCardStatus,
) {
	switch level {
	case StatusComplete:
		return bpb.ReportStatusRequest_BOOTSTRAP_STATUS_SUCCESS,
			bpb.ControlCardState_CONTROL_CARD_STATUS_INITIALIZED
	case StatusError:
		return bpb.ReportStatusRequest_BOOTSTRAP_STATUS_FAILURE,
			bpb.ControlCardState_CONTROL_CARD_STATUS_NOT_INITIALIZED
	case StatusInfo:
		fallthrough
	default:
		return bpb.ReportStatusRequest_BOOTSTRAP_STATUS_UNSPECIFIED,
			bpb.ControlCardState_CONTROL_CARD_STATUS_UNSPECIFIED
	}
}

// parseReportMessage takes a raw string (e.g., "error: image hash comparison failure" or "just a message")
// and returns the status, the clean message, and the card status.
func parseReportMessage(rawMsg string) (
	bpb.ReportStatusRequest_BootstrapStatus,
	string,
	bpb.ControlCardState_ControlCardStatus) {
	defaultLevel := StatusInfo
	level, message, found := strings.Cut(rawMsg, StatusDelimiter)

	// If no colon is found, or the level provided isn't one of our allowed keywords,
	// treat the whole raw string as the message and use the default level.
	if !found || (level != StatusInfo && level != StatusError && level != StatusComplete) {
		bStatus, cStatus := resolveStatus(defaultLevel)
		return bStatus, rawMsg, cStatus
	}

	bStatus, cStatus := resolveStatus(level)
	return bStatus, message, cStatus
}

// sendReportStreamV1 handles the V1 streaming reporting workflow.
// Mirrors the V0.6 approach: the report is sent as the initial stream
// message, triggering the server's challenge-response flow with the
// report held as pending until authentication completes.
// The identity varies based on the hardware profile.
func sendReportStreamV1(
	ctx context.Context,
	cfg *Config,
	client bpb.BootstrapClient,
	req *bpb.ReportStatusRequest,
) (bpb.Bootstrap_BootstrapStreamV1Client, error) {
	identity, idevidPriv, err := resolveV1Identity(cfg)
	if err != nil {
		return nil, err
	}
	req.Identity = identity

	// Wrap the report as the initial V1 stream message
	initialReq := &bpb.BootstrapStreamRequestV1{
		Type: &bpb.BootstrapStreamRequestV1_ReportStatusRequest{
			ReportStatusRequest: req,
		},
	}

	stream, _, err := AuthenticateStreamV1(
		ctx, cfg, client, idevidPriv, initialReq)
	if err != nil {
		return nil, err
	}

	return stream, nil
}

// closeAndDrainStream performs graceful teardown on a reporting stream.
func closeAndDrainStream(stream any) {
	switch s := stream.(type) {
	case bpb.Bootstrap_BootstrapStreamClient:
		if err := s.CloseSend(); err != nil {
			slog.Warn("failed to close report stream", "err", err)
		}
		for {
			if _, err := s.Recv(); err != nil {
				break
			}
		}
	case bpb.Bootstrap_BootstrapStreamV1Client:
		if err := s.CloseSend(); err != nil {
			slog.Warn("failed to close report stream", "err", err)
		}
		for {
			if _, err := s.Recv(); err != nil {
				break
			}
		}
	}
}

// initReportStreamFunc opens and authenticates a reporting stream,
// returning the stream (as any) for use with sendReportStatus.
type initReportStreamFunc func(
	ctx context.Context,
	cfg *Config,
	client bpb.BootstrapClient,
	req *bpb.ReportStatusRequest,
) (any, error)

// runReporting handles the simplified flow for sending status reports.
// It resolves the IDevID, authenticates with the server, and sends the reports.
func runReporting(ctx context.Context,
	cfg *Config,
	conn *grpc.ClientConn,
	chassis *bpb.ChassisDescriptor,
	controlCard *bpb.ControlCardState) error {

	// Wrappers needed: Go won't assign sendReportStreamV1 directly
	// because its concrete return type differs from the (any, error) signature.
	var initStream initReportStreamFunc
	if cfg.BootzProtocol == "v1.0" {
		initStream = func(ctx context.Context, cfg *Config,
			client bpb.BootstrapClient,
			req *bpb.ReportStatusRequest,
		) (any, error) {
			return sendReportStreamV1(ctx, cfg, client, req)
		}
	} else {
		initStream = func(ctx context.Context, cfg *Config,
			client bpb.BootstrapClient,
			req *bpb.ReportStatusRequest,
		) (any, error) {
			return sendReportStream(ctx, cfg, client, req)
		}
	}

	client := bpb.NewBootstrapClient(conn)

	// Process the first message to initiate the stream/handshake
	bStatus, msg, cStatus := parseReportMessage(cfg.ReportMessages[0])

	slog.Info("sending initial report message",
		"msg", msg, "status", bStatus.String())

	// Update the controlCard pointer so discovery state is reflected
	controlCard.Status = cStatus
	firstReq := buildReportStatusRequest(chassis, bStatus, msg, cStatus)

	stream, err := initStream(ctx, cfg, client, firstReq)
	if err != nil {
		return err
	}

	// Iterate over the remaining messages, sending each in turn
	for i, raw := range cfg.ReportMessages[1:] {
		bStatus, msg, cStatus := parseReportMessage(raw)

		slog.Info("sending additional report message",
			"msg", msg,
			"status", bStatus.String(),
			"index", i+1)

		controlCard.Status = cStatus
		nextReq := buildReportStatusRequest(chassis, bStatus, msg, cStatus)
		if err := sendReportStatus(stream, nextReq); err != nil {
			return fmt.Errorf("failed to send message %s(%d): %w",
				msg, i+1, err)
		}
	}

	closeAndDrainStream(stream)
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

	return runReporting(ctx, cfg, conn, chassis, card)
}
