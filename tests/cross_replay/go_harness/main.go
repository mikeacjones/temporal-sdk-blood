package main

import (
	"flag"
	"fmt"
	"os"
	"os/signal"
	"syscall"

	"go.temporal.io/sdk/activity"
	"go.temporal.io/sdk/client"
	"go.temporal.io/sdk/worker"
	"go.temporal.io/sdk/workflow"
)

func usage() {
	fmt.Fprintf(os.Stderr, "Usage:\n"+
		"  cross-replay-go sample-worker --server <host:port> [--namespace <ns>] --task-queue <tq> --sample <name>\n"+
		"  cross-replay-go replay-file --sample <name> --history <path> [--negative <kind>]\n")
	os.Exit(2)
}

func runSampleWorker(server string, namespace string, taskQueue string, sample string) error {
	c, err := client.Dial(client.Options{
		HostPort:  server,
		Namespace: namespace,
		Logger:    noopLogger{},
	})
	if err != nil {
		return fmt.Errorf("failed to dial temporal server %s: %w", server, err)
	}
	defer c.Close()

	w := worker.New(c, taskQueue, worker.Options{})

	switch sample {
	case "hello_activity":
		w.RegisterWorkflowWithOptions(SayHelloWorkflow, workflow.RegisterOptions{Name: "say_hello"})
		w.RegisterActivityWithOptions(GreetActivity, activity.RegisterOptions{Name: "greet"})
	case "hello_timer":
		w.RegisterWorkflowWithOptions(WaitTimerWorkflow, workflow.RegisterOptions{Name: "wait_timer"})
	case "hello_signal_query_update":
		w.RegisterWorkflowWithOptions(CounterWorkflow, workflow.RegisterOptions{Name: "Counter"})
	case "hello_child_workflow":
		w.RegisterWorkflowWithOptions(RunParentWorkflow, workflow.RegisterOptions{Name: "run_parent"})
		w.RegisterWorkflowWithOptions(GreetChildWorkflow, workflow.RegisterOptions{Name: "greet_child"})
	case "hello_continue_as_new":
		w.RegisterWorkflowWithOptions(RunPaginatedWorkflow, workflow.RegisterOptions{Name: "run_paginated"})
	case "money_transfer":
		w.RegisterWorkflowWithOptions(MoneyTransferWorkflow, workflow.RegisterOptions{Name: "MoneyTransfer"})
		w.RegisterActivityWithOptions(AccountWithdraw, activity.RegisterOptions{Name: "Account.withdraw"})
		w.RegisterActivityWithOptions(AccountDeposit, activity.RegisterOptions{Name: "Account.deposit"})
		w.RegisterActivityWithOptions(AccountRefund, activity.RegisterOptions{Name: "Account.refund"})
	default:
		return fmt.Errorf("unsupported Go sample worker: '%s'", sample)
	}

	stopCh := make(chan interface{}, 1)
	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, os.Interrupt, syscall.SIGTERM)
	go func() {
		<-sigCh
		close(stopCh)
	}()

	return w.Run(stopCh)
}

func main() {
	if len(os.Args) < 2 {
		usage()
	}

	switch os.Args[1] {
	case "sample-worker":
		fs := flag.NewFlagSet("sample-worker", flag.ExitOnError)
		server := fs.String("server", "127.0.0.1:7233", "Temporal server host:port")
		namespace := fs.String("namespace", "default", "Temporal namespace")
		taskQueue := fs.String("task-queue", "", "Task queue")
		sample := fs.String("sample", "", "Sample name")
		_ = fs.Parse(os.Args[2:])
		if *taskQueue == "" || *sample == "" {
			usage()
		}
		if err := runSampleWorker(*server, *namespace, *taskQueue, *sample); err != nil {
			fmt.Fprintf(os.Stderr, "error: %v\n", err)
			os.Exit(1)
		}
	case "replay-file":
		fs := flag.NewFlagSet("replay-file", flag.ExitOnError)
		sample := fs.String("sample", "", "Sample name")
		historyPath := fs.String("history", "", "Raw history JSON path")
		negative := fs.String("negative", "", "Optional negative control kind")
		_ = fs.Parse(os.Args[2:])
		if *sample == "" || *historyPath == "" {
			usage()
		}
		if err := runReplayFile(*sample, *historyPath, *negative); err != nil {
			fmt.Fprintf(os.Stderr, "error: %v\n", err)
			os.Exit(1)
		}
	default:
		usage()
	}
}
