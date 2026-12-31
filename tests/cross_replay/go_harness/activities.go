package main

import (
	"context"
	"fmt"
	"strings"

	"go.temporal.io/sdk/temporal"
)

type GreetInput struct {
	Name string `json:"name"`
}

type GreetOutput struct {
	Greeting string `json:"greeting"`
}

type AccountOp struct {
	IdempotencyKey string `json:"idempotency_key"`
	Account        string `json:"account"`
	AmountCents    int64  `json:"amount_cents"`
}

func GreetActivity(_ context.Context, input GreetInput) (GreetOutput, error) {
	if input.Name == "" {
		return GreetOutput{}, temporal.NewNonRetryableApplicationError(
			"name must not be empty",
			"InvalidGreetingInput",
			nil,
		)
	}
	return GreetOutput{
		Greeting: fmt.Sprintf("Hello, %s!", input.Name),
	}, nil
}

func WrongGreetActivity(_ context.Context, input GreetInput) (GreetOutput, error) {
	return GreetOutput{
		Greeting: fmt.Sprintf("Wrong, %s!", input.Name),
	}, nil
}

func AccountWithdraw(_ context.Context, op AccountOp) (string, error) {
	if op.AmountCents <= 0 {
		return "", temporal.NewNonRetryableApplicationError(
			"amount_cents must be positive",
			"InvalidAmount",
			nil,
		)
	}
	return fmt.Sprintf("wd:%s:%s:%d", op.IdempotencyKey, op.Account, op.AmountCents), nil
}

func AccountDeposit(_ context.Context, op AccountOp) (string, error) {
	if strings.HasPrefix(op.Account, "closed-") {
		return "", temporal.NewNonRetryableApplicationError(
			"target account closed",
			"AccountClosed",
			nil,
		)
	}
	return fmt.Sprintf("dep:%s:%s:%d", op.IdempotencyKey, op.Account, op.AmountCents), nil
}

func AccountRefund(_ context.Context, op AccountOp) (string, error) {
	return fmt.Sprintf("ref:%s:%s:%d", op.IdempotencyKey, op.Account, op.AmountCents), nil
}
