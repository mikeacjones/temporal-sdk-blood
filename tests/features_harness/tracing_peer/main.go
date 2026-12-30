package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"os"
	"strings"
	"time"

	"go.opentelemetry.io/otel/propagation"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	commonpb "go.temporal.io/api/common/v1"
	enumspb "go.temporal.io/api/enums/v1"
	"go.temporal.io/sdk/client"
	"go.temporal.io/sdk/contrib/opentelemetry"
	"go.temporal.io/sdk/converter"
	"go.temporal.io/sdk/interceptor"
	"go.temporal.io/sdk/log"
	"go.temporal.io/sdk/worker"
	"go.temporal.io/sdk/workflow"
	"google.golang.org/protobuf/proto"
)

const encoding = "binary/encrypted"

type wrappingCodec struct{}

func (wrappingCodec) Encode(payloads []*commonpb.Payload) ([]*commonpb.Payload, error) {
	result := make([]*commonpb.Payload, len(payloads))
	for i, payload := range payloads {
		if string(payload.Metadata["encoding"]) == encoding {
			return nil, fmt.Errorf("payload encoded twice")
		}
		data, err := proto.Marshal(payload)
		if err != nil {
			return nil, err
		}
		for j := range data {
			data[j] ^= 0x5a
		}
		result[i] = &commonpb.Payload{
			Metadata: map[string][]byte{"encoding": []byte(encoding)},
			Data:     data,
		}
	}
	return result, nil
}

func (wrappingCodec) Decode(payloads []*commonpb.Payload) ([]*commonpb.Payload, error) {
	result := make([]*commonpb.Payload, len(payloads))
	for i, payload := range payloads {
		if string(payload.Metadata["encoding"]) != encoding {
			return nil, fmt.Errorf("expected encoded payload, got %q", payload.Metadata["encoding"])
		}
		data := append([]byte(nil), payload.Data...)
		for j := range data {
			data[j] ^= 0x5a
		}
		result[i] = new(commonpb.Payload)
		if err := proto.Unmarshal(data, result[i]); err != nil {
			return nil, err
		}
	}
	return result, nil
}

func encodedHeadersWorkflow(ctx workflow.Context, message string) (map[string]string, error) {
	span, ok := opentelemetry.SpanFromWorkflowContext(ctx)
	if !ok || !span.SpanContext().IsValid() {
		return nil, fmt.Errorf("no active workflow tracing span")
	}
	return map[string]string{
		"message": message,
		"traceId": span.SpanContext().TraceID().String(),
	}, nil
}

func main() {
	role := flag.String("role", "", "peer role: worker or client")
	server := flag.String("server", "", "Temporal server address host:port")
	namespace := flag.String("namespace", "default", "Temporal namespace")
	taskQueue := flag.String("task-queue", "", "Task queue")
	workflowID := flag.String("workflow-id", "", "Workflow ID (client role)")
	readyFile := flag.String("ready-file", "", "Path to write when worker is ready")
	stopFile := flag.String("stop-file", "", "Path whose creation stops the worker")
	flag.Parse()

	if *server == "" || *taskQueue == "" || (*role != "worker" && *role != "client") {
		fmt.Fprintf(os.Stderr, "usage: tracing_peer --role worker|client --server <addr> --task-queue <tq> ...\n")
		os.Exit(2)
	}

	provider := sdktrace.NewTracerProvider()
	tracer := provider.Tracer("encoded-headers-go-peer")
	tracingInterceptor, err := opentelemetry.NewTracingInterceptor(opentelemetry.TracerOptions{
		Tracer:            tracer,
		EncodeHeaders:     true,
		TextMapPropagator: propagation.TraceContext{},
	})
	if err != nil {
		fmt.Fprintf(os.Stderr, "failed to create tracing interceptor: %v\n", err)
		os.Exit(1)
	}

	dataConverter := converter.NewCodecDataConverter(converter.GetDefaultDataConverter(), wrappingCodec{})
	c, err := client.Dial(client.Options{
		HostPort:      *server,
		Namespace:     *namespace,
		DataConverter: dataConverter,
		Interceptors:  []interceptor.ClientInterceptor{tracingInterceptor},
		Logger:        log.NewStructuredLogger(slog.New(slog.NewTextHandler(io.Discard, nil))),
	})
	if err != nil {
		fmt.Fprintf(os.Stderr, "failed to dial Temporal server %s: %v\n", *server, err)
		os.Exit(1)
	}
	defer c.Close()

	if *role == "worker" {
		w := worker.New(c, *taskQueue, worker.Options{
			Interceptors: []interceptor.WorkerInterceptor{tracingInterceptor},
		})
		w.RegisterWorkflowWithOptions(encodedHeadersWorkflow, workflow.RegisterOptions{Name: "workflow"})
		if err := w.Start(); err != nil {
			fmt.Fprintf(os.Stderr, "failed to start Go peer worker: %v\n", err)
			os.Exit(1)
		}
		defer w.Stop()

		if *readyFile != "" {
			if err := os.WriteFile(*readyFile, []byte("ready\n"), 0o600); err != nil {
				fmt.Fprintf(os.Stderr, "failed to write ready file: %v\n", err)
				os.Exit(1)
			}
		}

		deadline := time.Now().Add(45 * time.Second)
		for time.Now().Before(deadline) {
			if *stopFile != "" {
				if _, err := os.Stat(*stopFile); err == nil {
					return
				}
			}
			time.Sleep(25 * time.Millisecond)
		}
		fmt.Fprintf(os.Stderr, "Go peer worker timed out waiting for stop signal\n")
		os.Exit(1)
	}

	// Client role: start workflow on Blood worker, verify encoded header + traceId + result.
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	ctx, parent := tracer.Start(ctx, "go-peer-caller")
	defer parent.End()

	run, err := c.ExecuteWorkflow(ctx, client.StartWorkflowOptions{
		ID:                       *workflowID,
		TaskQueue:                *taskQueue,
		WorkflowExecutionTimeout: 20 * time.Second,
	}, "workflow", "hello")
	if err != nil {
		fmt.Fprintf(os.Stderr, "Go peer ExecuteWorkflow failed: %v\n", err)
		os.Exit(1)
	}

	var result map[string]string
	if err := run.Get(ctx, &result); err != nil {
		fmt.Fprintf(os.Stderr, "Go peer workflow result failed: %v\n", err)
		os.Exit(1)
	}

	expectedTraceID := parent.SpanContext().TraceID().String()
	if result["message"] != "hello" || result["traceId"] != expectedTraceID {
		fmt.Fprintf(os.Stderr, "Go peer mismatch: expected message=hello traceId=%s, got %v\n", expectedTraceID, result)
		os.Exit(1)
	}

	iter := c.GetWorkflowHistory(ctx, run.GetID(), run.GetRunID(), false, enumspb.HISTORY_EVENT_FILTER_TYPE_ALL_EVENT)
	foundHeader := false
	for iter.HasNext() {
		event, err := iter.Next()
		if err != nil {
			fmt.Fprintf(os.Stderr, "Go peer history fetch failed: %v\n", err)
			os.Exit(1)
		}
		if failed := event.GetWorkflowTaskFailedEventAttributes(); failed != nil {
			fmt.Fprintf(os.Stderr, "Go peer observed WorkflowTaskFailed: %v\n", failed.Failure)
			os.Exit(1)
		}
		if started := event.GetWorkflowExecutionStartedEventAttributes(); started != nil {
			header := started.Header.GetFields()["_tracer-data"]
			if header == nil {
				fmt.Fprintf(os.Stderr, "Go peer history missing _tracer-data header\n")
				os.Exit(1)
			}
			decoded, err := (wrappingCodec{}).Decode([]*commonpb.Payload{header})
			if err != nil {
				fmt.Fprintf(os.Stderr, "Go peer failed to decode _tracer-data: %v\n", err)
				os.Exit(1)
			}
			var carrier map[string]string
			if err := json.Unmarshal(decoded[0].Data, &carrier); err != nil {
				fmt.Fprintf(os.Stderr, "Go peer failed to parse _tracer-data JSON: %v\n", err)
				os.Exit(1)
			}
			parts := strings.Split(carrier["traceparent"], "-")
			if len(parts) != 4 || parts[1] != expectedTraceID {
				fmt.Fprintf(os.Stderr, "Go peer traceparent mismatch: %v\n", carrier)
				os.Exit(1)
			}
			foundHeader = true
		}
	}
	if !foundHeader {
		fmt.Fprintf(os.Stderr, "Go peer did not observe WorkflowExecutionStarted header\n")
		os.Exit(1)
	}

	fmt.Printf("OK trace_id=%s run_id=%s\n", expectedTraceID, run.GetRunID())
}
