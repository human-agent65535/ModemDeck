package communication

import (
	"errors"
	"fmt"

	"github.com/human-agent65535/modemdeck/internal/agentclient"
)

type ErrorCode string

const (
	CodeInvalidArgument      ErrorCode = "invalid_argument"
	CodeNotFound             ErrorCode = "not_found"
	CodeConflict             ErrorCode = "conflict"
	CodeRequestPending       ErrorCode = "request_pending"
	CodeRequestIndeterminate ErrorCode = "request_indeterminate"
	CodeRequestFailed        ErrorCode = "request_failed"
	CodeNotSupported         ErrorCode = "not_supported"
	CodeFailedPrecondition   ErrorCode = "failed_precondition"
	CodePermissionDenied     ErrorCode = "permission_denied"
	CodeNetworkRejected      ErrorCode = "network_rejected"
	CodeUnavailable          ErrorCode = "unavailable"
	CodeVerification         ErrorCode = "verification_failed"
	CodeInternal             ErrorCode = "internal"
)

type Error struct {
	Code      ErrorCode
	Operation string
	Message   string
	Cause     error
}

func (e *Error) Error() string {
	if e == nil {
		return "<nil>"
	}
	if e.Operation == "" {
		return e.Message
	}
	return fmt.Sprintf("%s: %s", e.Operation, e.Message)
}

func (e *Error) Unwrap() error {
	if e == nil {
		return nil
	}
	return e.Cause
}

func (e *Error) Is(target error) bool {
	other, ok := target.(*Error)
	return ok && e != nil && e.Code == other.Code
}

var (
	ErrInvalidArgument      = &Error{Code: CodeInvalidArgument}
	ErrNotFound             = &Error{Code: CodeNotFound}
	ErrConflict             = &Error{Code: CodeConflict}
	ErrRequestPending       = &Error{Code: CodeRequestPending}
	ErrRequestIndeterminate = &Error{Code: CodeRequestIndeterminate}
	ErrRequestFailed        = &Error{Code: CodeRequestFailed}
	ErrNotSupported         = &Error{Code: CodeNotSupported}
	ErrFailedPrecondition   = &Error{Code: CodeFailedPrecondition}
	ErrPermissionDenied     = &Error{Code: CodePermissionDenied}
	ErrNetworkRejected      = &Error{Code: CodeNetworkRejected}
	ErrUnavailable          = &Error{Code: CodeUnavailable}
	ErrVerification         = &Error{Code: CodeVerification}
	ErrInternal             = &Error{Code: CodeInternal}
	// ErrCallOutcomeIndeterminate marks a failed call command whose effect on the
	// call no complete authoritative snapshot has settled. The HTTP ownership
	// layer must retain the call's record until a later snapshot resolves it.
	ErrCallOutcomeIndeterminate = errors.New("call outcome is indeterminate")
	// ErrMessageUnconfirmed marks a failed send that the modem may have carried
	// out all the same, so that sending again could deliver the message twice.
	ErrMessageUnconfirmed = errors.New("message may have been sent")
)

func operationError(code ErrorCode, operation, message string, cause error) error {
	return &Error{Code: code, Operation: operation, Message: message, Cause: cause}
}

func unconfirmedMessage(err error) error {
	return fmt.Errorf("%w: %w", err, ErrMessageUnconfirmed)
}

func translateAgentError(operation string, err error) error {
	class, agentError, ok := agentclient.ClassifyOperationError(err)
	if !ok {
		return operationError(CodeUnavailable, operation, "host agent is unavailable", err)
	}
	// Every Agent class is a communication error code of the same name.
	return operationError(ErrorCode(class), operation, agentError.Message, err)
}
