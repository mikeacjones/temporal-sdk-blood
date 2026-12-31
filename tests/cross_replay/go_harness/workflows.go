package main

import (
	"fmt"
	"time"

	"go.temporal.io/sdk/temporal"
	"go.temporal.io/sdk/workflow"
)

type TimerInput struct {
	Label   string `json:"label"`
	DelayMs int64  `json:"delay_ms"`
}

type TimerOutput struct {
	Label   string `json:"label"`
	DelayMs int64  `json:"delay_ms"`
	Fired   bool   `json:"fired"`
}

type CounterInput struct {
	Initial int64 `json:"initial"`
}

type ParentInput struct {
	Name string `json:"name"`
}

type ParentOutput struct {
	ChildGreeting string `json:"child_greeting"`
}

type TransferRequest struct {
	ReferenceID     string `json:"reference_id"`
	SourceAccount   string `json:"source_account"`
	TargetAccount   string `json:"target_account"`
	AmountCents     int64  `json:"amount_cents"`
	RequireApproval bool   `json:"require_approval"`
}

type TransferReceipt struct {
	ReferenceID string `json:"reference_id"`
	WithdrawTx  string `json:"withdraw_tx"`
	DepositTx   string `json:"deposit_tx"`
	ApprovedBy  string `json:"approved_by"`
}

// 1. hello_activity ("say_hello")
func SayHelloWorkflow(ctx workflow.Context, input GreetInput) (GreetOutput, error) {
	ao := workflow.ActivityOptions{
		ActivityID:          "1",
		StartToCloseTimeout: 10 * time.Second,
	}
	ctx = workflow.WithActivityOptions(ctx, ao)
	var out GreetOutput
	err := workflow.ExecuteActivity(ctx, "greet", input).Get(ctx, &out)
	return out, err
}

// 2. hello_timer ("wait_timer")
func WaitTimerWorkflow(ctx workflow.Context, input TimerInput) (TimerOutput, error) {
	if input.DelayMs <= 0 {
		return TimerOutput{}, temporal.NewNonRetryableApplicationError(
			"delay_ms must be positive",
			"InvalidTimerInput",
			nil,
		)
	}
	if err := workflow.Sleep(ctx, time.Duration(input.DelayMs)*time.Millisecond); err != nil {
		return TimerOutput{}, err
	}
	return TimerOutput{
		Label:   input.Label,
		DelayMs: input.DelayMs,
		Fired:   true,
	}, nil
}

// 3. hello_signal_query_update ("Counter")
func CounterWorkflow(ctx workflow.Context, input CounterInput) (int64, error) {
	value := input.Initial
	finished := false

	if err := workflow.SetQueryHandler(ctx, "get_counter", func() (int64, error) {
		return value, nil
	}); err != nil {
		return 0, err
	}

	if err := workflow.SetUpdateHandlerWithOptions(
		ctx,
		"set_counter",
		func(_ workflow.Context, nextValue int64) (int64, error) {
			value = nextValue
			return value, nil
		},
		workflow.UpdateHandlerOptions{
			Validator: func(_ workflow.Context, nextValue int64) error {
				if nextValue < 0 {
					return temporal.NewNonRetryableApplicationError(
						"counter must be non-negative",
						"InvalidCounterValue",
						nil,
					)
				}
				if finished {
					return temporal.NewNonRetryableApplicationError(
						"counter workflow already finished",
						"CounterFinished",
						nil,
					)
				}
				return nil
			},
		},
	); err != nil {
		return 0, err
	}

	incCh := workflow.GetSignalChannel(ctx, "increment")
	completeCh := workflow.GetSignalChannel(ctx, "complete")

	selector := workflow.NewSelector(ctx)
	selector.AddReceive(incCh, func(c workflow.ReceiveChannel, _ bool) {
		var delta int64
		c.Receive(ctx, &delta)
		value += delta
	})
	selector.AddReceive(completeCh, func(c workflow.ReceiveChannel, _ bool) {
		c.Receive(ctx, nil)
		finished = true
	})

	for !finished {
		selector.Select(ctx)
	}

	// Drain any buffered signals before completing.
	for incCh.ReceiveAsync(nil) {
	}

	if err := workflow.Await(ctx, func() bool {
		return workflow.AllHandlersFinished(ctx)
	}); err != nil {
		return 0, err
	}

	return value, nil
}

// 4. hello_child_workflow ("run_parent", "greet_child")
func GreetChildWorkflow(_ workflow.Context, name string) (string, error) {
	if name == "" {
		return "", temporal.NewNonRetryableApplicationError(
			"child name must not be empty",
			"InvalidChildInput",
			nil,
		)
	}
	return fmt.Sprintf("Hello from child, %s!", name), nil
}

func RunParentWorkflow(ctx workflow.Context, input ParentInput) (ParentOutput, error) {
	cwo := workflow.ChildWorkflowOptions{
		WorkflowID: workflow.GetInfo(ctx).WorkflowExecution.ID + "-child",
	}
	childCtx := workflow.WithChildOptions(ctx, cwo)
	var greeting string
	err := workflow.ExecuteChildWorkflow(childCtx, "greet_child", input.Name).Get(ctx, &greeting)
	if err != nil {
		return ParentOutput{}, err
	}
	return ParentOutput{ChildGreeting: greeting}, nil
}

// 5. hello_continue_as_new ("run_paginated")
func RunPaginatedWorkflow(ctx workflow.Context, steps []string) ([]string, error) {
	if len(steps) == 0 {
		return nil, temporal.NewNonRetryableApplicationError(
			"steps must contain at least one initial entry",
			"InvalidPaginationInput",
			nil,
		)
	}
	if len(steps) < 2 {
		next := append(append([]string{}, steps...), fmt.Sprintf("step-%d", len(steps)+1))
		return nil, workflow.NewContinueAsNewError(ctx, "run_paginated", next)
	}
	return steps, nil
}

// 6. money_transfer ("MoneyTransfer")
func MoneyTransferWorkflow(ctx workflow.Context, request TransferRequest) (TransferReceipt, error) {
	stage := "ready"
	holdApproved := !request.RequireApproval
	approvedBy := "auto"
	if request.RequireApproval {
		stage = "awaiting_approval"
		approvedBy = ""
	}
	withdrawn := false
	refunded := false

	if err := workflow.SetQueryHandler(ctx, "status", func() (string, error) {
		return fmt.Sprintf(
			"%s:stage=%s:withdrawn=%t:refunded=%t:approved_by=%s",
			request.ReferenceID, stage, withdrawn, refunded, approvedBy,
		), nil
	}); err != nil {
		return TransferReceipt{}, err
	}

	if err := workflow.SetUpdateHandlerWithOptions(
		ctx,
		"approve_hold",
		func(_ workflow.Context, approver string) (string, error) {
			holdApproved = true
			approvedBy = approver
			stage = "approved"
			return fmt.Sprintf("approved:%s", approver), nil
		},
		workflow.UpdateHandlerOptions{
			Validator: func(_ workflow.Context, approver string) error {
				if approver == "" {
					return temporal.NewNonRetryableApplicationError(
						"approver must not be empty",
						"InvalidApprover",
						nil,
					)
				}
				if holdApproved {
					return temporal.NewNonRetryableApplicationError(
						"transfer hold already approved",
						"AlreadyApproved",
						nil,
					)
				}
				return nil
			},
		},
	); err != nil {
		return TransferReceipt{}, err
	}

	if request.RequireApproval {
		if err := workflow.Await(ctx, func() bool { return holdApproved }); err != nil {
			return TransferReceipt{}, err
		}
	}

	stage = "withdrawing"
	var withdrawTx string
	withdrawCtx := workflow.WithActivityOptions(ctx, workflow.ActivityOptions{
		ActivityID:          "1",
		StartToCloseTimeout: 15 * time.Second,
	})
	if err := workflow.ExecuteActivity(withdrawCtx, "Account.withdraw", AccountOp{
		IdempotencyKey: fmt.Sprintf("wd-%s", request.ReferenceID),
		Account:        request.SourceAccount,
		AmountCents:    request.AmountCents,
	}).Get(ctx, &withdrawTx); err != nil {
		return TransferReceipt{}, err
	}
	withdrawn = true
	stage = "depositing"

	var depositTx string
	depositCtx := workflow.WithActivityOptions(ctx, workflow.ActivityOptions{
		ActivityID:          "2",
		StartToCloseTimeout: 15 * time.Second,
	})
	if err := workflow.ExecuteActivity(depositCtx, "Account.deposit", AccountOp{
		IdempotencyKey: fmt.Sprintf("dep-%s", request.ReferenceID),
		Account:        request.TargetAccount,
		AmountCents:    request.AmountCents,
	}).Get(ctx, &depositTx); err != nil {
		discCtx, _ := workflow.NewDisconnectedContext(ctx)
		discActCtx := workflow.WithActivityOptions(discCtx, workflow.ActivityOptions{
			ActivityID:          "3",
			StartToCloseTimeout: 15 * time.Second,
		})
		var refundTx string
		if refundErr := workflow.ExecuteActivity(discActCtx, "Account.refund", AccountOp{
			IdempotencyKey: fmt.Sprintf("ref-%s", request.ReferenceID),
			Account:        request.SourceAccount,
			AmountCents:    request.AmountCents,
		}).Get(discCtx, &refundTx); refundErr != nil {
			return TransferReceipt{}, refundErr
		}
		refunded = true
		stage = "refunded"
		return TransferReceipt{}, temporal.NewApplicationErrorWithCause("Activity task failed", "", err)
	}

	if err := workflow.Await(ctx, func() bool {
		return workflow.AllHandlersFinished(ctx)
	}); err != nil {
		return TransferReceipt{}, err
	}
	stage = "completed"

	return TransferReceipt{
		ReferenceID: request.ReferenceID,
		WithdrawTx:  withdrawTx,
		DepositTx:   depositTx,
		ApprovedBy:  approvedBy,
	}, nil
}

// ---------------------------------------------------------------------------
// Negative-control workflows (deliberate nondeterminism)
// ---------------------------------------------------------------------------

func NegChangedActivityWorkflow(ctx workflow.Context, input GreetInput) (GreetOutput, error) {
	ao := workflow.ActivityOptions{ActivityID: "1", StartToCloseTimeout: 10 * time.Second}
	ctx = workflow.WithActivityOptions(ctx, ao)
	var out GreetOutput
	err := workflow.ExecuteActivity(ctx, "wrong_greet", input).Get(ctx, &out)
	return out, err
}

func NegMissingTimerWorkflow(_ workflow.Context, input TimerInput) (TimerOutput, error) {
	return TimerOutput{
		Label:   input.Label,
		DelayMs: input.DelayMs,
		Fired:   true,
	}, nil
}

func NegExtraActivityWorkflow(ctx workflow.Context, input GreetInput) (GreetOutput, error) {
	ao := workflow.ActivityOptions{StartToCloseTimeout: 10 * time.Second}
	ctx = workflow.WithActivityOptions(ctx, ao)
	var first GreetOutput
	if err := workflow.ExecuteActivity(ctx, "greet", input).Get(ctx, &first); err != nil {
		return GreetOutput{}, err
	}
	var second GreetOutput
	err := workflow.ExecuteActivity(ctx, "greet", input).Get(ctx, &second)
	return second, err
}

func NegIncompatibleOrderWorkflow(ctx workflow.Context, request TransferRequest) (TransferReceipt, error) {
	ao := workflow.ActivityOptions{ActivityID: "1", StartToCloseTimeout: 15 * time.Second}
	ctx = workflow.WithActivityOptions(ctx, ao)
	var depositTx string
	if err := workflow.ExecuteActivity(ctx, "Account.deposit", AccountOp{
		IdempotencyKey: fmt.Sprintf("dep-%s", request.ReferenceID),
		Account:        request.TargetAccount,
		AmountCents:    request.AmountCents,
	}).Get(ctx, &depositTx); err != nil {
		return TransferReceipt{}, err
	}
	return TransferReceipt{
		ReferenceID: request.ReferenceID,
		DepositTx:   depositTx,
		ApprovedBy:  "auto",
	}, nil
}
