package main

import (
	"encoding/json"
	"fmt"
	"os"
	"strings"

	"go.temporal.io/sdk/client"
	"go.temporal.io/sdk/log"
	"go.temporal.io/sdk/worker"
	"go.temporal.io/sdk/workflow"
)

const exitNondeterminism = 10

type noopLogger struct{}

func (noopLogger) Debug(string, ...interface{}) {}
func (noopLogger) Info(string, ...interface{})  {}
func (noopLogger) Warn(string, ...interface{})  {}
func (noopLogger) Error(string, ...interface{}) {}

var _ log.Logger = noopLogger{}

func isGenuineNondeterminism(err error) bool {
	if err == nil {
		return false
	}
	msg := strings.ToLower(err.Error())
	// Explicitly exclude parse, I/O, and registration/unknown-workflow errors.
	for _, nonNondet := range []string{
		"unable to find workflow type",
		"workflow type not registered",
		"invalid character",
		"unexpected end of json",
		"proto:",
		"no such file",
		"empty history",
	} {
		if strings.Contains(msg, nonNondet) {
			return false
		}
	}
	return strings.Contains(msg, "tmprl1100") ||
		strings.Contains(msg, "nondeterminism") ||
		strings.Contains(msg, "nondeterministic") ||
		strings.Contains(msg, "non-determinism") ||
		strings.Contains(msg, "mismatch") ||
		strings.Contains(msg, "unhandled command")
}

// extractOriginalExecution pulls workflowId and originalExecutionRunId from Event 1
// of a raw Temporal CLI history JSON so deterministic child workflow IDs derived from
// `workflow.GetInfo(ctx).WorkflowExecution.ID` match during replay.
func extractOriginalExecution(rawBytes []byte) workflow.Execution {
	var doc struct {
		Events []struct {
			Attrs *struct {
				WorkflowID             string `json:"workflowId"`
				OriginalExecutionRunID string `json:"originalExecutionRunId"`
			} `json:"workflowExecutionStartedEventAttributes"`
		} `json:"events"`
	}
	if err := json.Unmarshal(rawBytes, &doc); err != nil || len(doc.Events) == 0 || doc.Events[0].Attrs == nil {
		return workflow.Execution{}
	}
	return workflow.Execution{
		ID:    doc.Events[0].Attrs.WorkflowID,
		RunID: doc.Events[0].Attrs.OriginalExecutionRunID,
	}
}

func runReplayFile(sample string, historyPath string, negative string) error {
	replayer := worker.NewWorkflowReplayer()

	if negative != "" {
		switch negative {
		case "changed_activity_type":
			replayer.RegisterWorkflowWithOptions(NegChangedActivityWorkflow, workflow.RegisterOptions{Name: "say_hello"})
		case "missing_timer":
			replayer.RegisterWorkflowWithOptions(NegMissingTimerWorkflow, workflow.RegisterOptions{Name: "wait_timer"})
		case "extra_activity":
			replayer.RegisterWorkflowWithOptions(NegExtraActivityWorkflow, workflow.RegisterOptions{Name: "say_hello"})
		case "incompatible_order":
			replayer.RegisterWorkflowWithOptions(NegIncompatibleOrderWorkflow, workflow.RegisterOptions{Name: "MoneyTransfer"})
		default:
			return fmt.Errorf("REGISTRATION: unknown negative control '%s'", negative)
		}
	} else {
		switch sample {
		case "hello_activity":
			replayer.RegisterWorkflowWithOptions(SayHelloWorkflow, workflow.RegisterOptions{Name: "say_hello"})
		case "hello_timer":
			replayer.RegisterWorkflowWithOptions(WaitTimerWorkflow, workflow.RegisterOptions{Name: "wait_timer"})
		case "hello_signal_query_update":
			replayer.RegisterWorkflowWithOptions(CounterWorkflow, workflow.RegisterOptions{Name: "Counter"})
		case "hello_child_workflow":
			replayer.RegisterWorkflowWithOptions(RunParentWorkflow, workflow.RegisterOptions{Name: "run_parent"})
			replayer.RegisterWorkflowWithOptions(GreetChildWorkflow, workflow.RegisterOptions{Name: "greet_child"})
		case "hello_continue_as_new":
			replayer.RegisterWorkflowWithOptions(RunPaginatedWorkflow, workflow.RegisterOptions{Name: "run_paginated"})
		case "money_transfer":
			replayer.RegisterWorkflowWithOptions(MoneyTransferWorkflow, workflow.RegisterOptions{Name: "MoneyTransfer"})
		default:
			return fmt.Errorf("REGISTRATION: unsupported Go sample '%s'", sample)
		}
	}

	rawBytes, readErr := os.ReadFile(historyPath)
	if readErr != nil {
		return fmt.Errorf("HISTORY_PARSE: %w", readErr)
	}
	origExec := extractOriginalExecution(rawBytes)

	var err error
	if origExec.ID != "" {
		f, openErr := os.Open(historyPath)
		if openErr != nil {
			return fmt.Errorf("HISTORY_PARSE: %w", openErr)
		}
		defer f.Close()
		hist, parseErr := client.HistoryFromJSON(f, client.HistoryJSONOptions{})
		if parseErr != nil {
			return fmt.Errorf("HISTORY_PARSE: %w", parseErr)
		}
		err = replayer.ReplayWorkflowHistoryWithOptions(
			noopLogger{},
			hist,
			worker.ReplayWorkflowHistoryOptions{
				OriginalExecution: origExec,
			},
		)
	} else {
		err = replayer.ReplayWorkflowHistoryFromJSONFile(noopLogger{}, historyPath)
	}

	if err == nil {
		fmt.Printf("PASS go-replay-file %s (%s)\n", sample, historyPath)
		return nil
	}

	if isGenuineNondeterminism(err) {
		fmt.Fprintf(os.Stderr, "NONDETERMINISM: %v\n", err)
		os.Exit(exitNondeterminism)
	}
	return fmt.Errorf("REPLAY_ERROR: %w", err)
}
