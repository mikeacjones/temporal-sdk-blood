package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	commonpb "go.temporal.io/api/common/v1"
	"go.temporal.io/sdk/client"
	"go.temporal.io/sdk/contrib/workflowstreams"
	"go.temporal.io/sdk/converter"
	"go.temporal.io/sdk/worker"
	"go.temporal.io/sdk/workflow"
	"google.golang.org/protobuf/proto"
)

type interopEvent struct {
	Kind  string `json:"kind"`
	Seq   int64  `json:"seq"`
	Label string `json:"label"`
}

type goWorkflowInput struct {
	Generation int                                 `json:"generation"`
	Prior      *workflowstreams.WorkflowStreamState `json:"prior,omitempty"`
}

type fixtureOutput struct {
	PublishSignal string                          `json:"publish_signal"`
	PollUpdate    string                          `json:"poll_update"`
	OffsetQuery   string                          `json:"offset_query"`
	ItemJSONHi    string                          `json:"item_json_hi"`
	ItemBytes     string                          `json:"item_bytes_0001ff"`
	ItemNull      string                          `json:"item_binary_null"`
	PublishInput  workflowstreams.PublishInput    `json:"publish_input"`
	PollInput     workflowstreams.PollInput       `json:"poll_input"`
	PollResult    workflowstreams.PollResult      `json:"poll_result"`
	Snapshot      workflowstreams.WorkflowStreamState `json:"snapshot"`
}

func encodePayloadB64(dc converter.DataConverter, value any) (string, error) {
	p, err := dc.ToPayload(value)
	if err != nil {
		return "", err
	}
	raw, err := proto.Marshal(p)
	if err != nil {
		return "", err
	}
	return base64.StdEncoding.EncodeToString(raw), nil
}

func dumpFixtures() error {
	dc := converter.GetDefaultDataConverter()
	hiB64, err := encodePayloadB64(dc, "hi")
	if err != nil {
		return err
	}
	bytesB64, err := encodePayloadB64(dc, []byte{0x00, 0x01, 0xFF})
	if err != nil {
		return err
	}
	nullB64, err := encodePayloadB64(dc, nil)
	if err != nil {
		return err
	}

	out := fixtureOutput{
		PublishSignal: workflowstreams.PublishSignalName,
		PollUpdate:    workflowstreams.PollUpdateName,
		OffsetQuery:   workflowstreams.OffsetQueryName,
		ItemJSONHi:    hiB64,
		ItemBytes:     bytesB64,
		ItemNull:      nullB64,
		PublishInput: workflowstreams.PublishInput{
			Items: []workflowstreams.PublishEntry{
				{Topic: "events", Data: hiB64},
				{Topic: "blobs", Data: bytesB64},
			},
			PublisherID: "pub-1",
			Sequence:    7,
		},
		PollInput: workflowstreams.PollInput{
			Topics:     []string{"events", "blobs"},
			FromOffset: 3,
		},
		PollResult: workflowstreams.PollResult{
			Items: []workflowstreams.WireItem{
				{Topic: "events", Data: nullB64, Offset: 3},
			},
			NextOffset: 4,
			MoreReady:  true,
		},
		Snapshot: workflowstreams.WorkflowStreamState{
			Log: []workflowstreams.WireItem{
				{Topic: "events", Data: hiB64, Offset: 0},
			},
			BaseOffset: 10,
			PublisherSeqs: map[string]int64{
				"pub-a": 5,
				"pub-b": 2,
			},
			PublisherLastSeen: map[string]float64{
				"pub-a": 1700000000,
				"pub-b": 1700000001.5,
			},
		},
	}

	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	return enc.Encode(out)
}

func publishToBlood(serverAddr, namespace, workflowID, topicName string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	c, err := client.Dial(client.Options{
		HostPort:  serverAddr,
		Namespace: namespace,
	})
	if err != nil {
		return fmt.Errorf("dial temporal server: %w", err)
	}
	defer c.Close()

	// Wait briefly for Blood host workflow to become queryable.
	ws := workflowstreams.NewClient(c, workflowID, workflowstreams.Options{
		BatchInterval:    50 * time.Millisecond,
		MaxRetryDuration: 30 * time.Second,
	})
	defer func() { _ = ws.Close(ctx) }()

	var initialOffset int64
	for {
		initialOffset, err = ws.GetOffset(ctx)
		if err == nil {
			break
		}
		if ctx.Err() != nil {
			return fmt.Errorf("blood workflow never exposed stream offset: %w", err)
		}
		time.Sleep(50 * time.Millisecond)
	}

	// Publish two typed items via Go workflowstreams publisher and flush.
	topic := ws.Topic(topicName)
	topic.Publish(interopEvent{Kind: "go", Seq: 1, Label: "alpha"}, false)
	topic.Publish(interopEvent{Kind: "go", Seq: 2, Label: "beta"}, true)
	if err := ws.Flush(ctx); err != nil {
		return fmt.Errorf("flush go publisher: %w", err)
	}

	// Send an explicit duplicate signal (same publisher_id & sequence) to confirm
	// Blood deduplicates Go-formatted PublishInput envelopes.
	dc := converter.GetDefaultDataConverter()
	dupB64, err := encodePayloadB64(dc, interopEvent{Kind: "go-dup", Seq: 99, Label: "dup"})
	if err != nil {
		return err
	}
	dupBatch := workflowstreams.PublishInput{
		Items:       []workflowstreams.PublishEntry{{Topic: topicName, Data: dupB64}},
		PublisherID: "go-dup-pub",
		Sequence:    1,
	}
	if err := c.SignalWorkflow(ctx, workflowID, "", workflowstreams.PublishSignalName, dupBatch); err != nil {
		return fmt.Errorf("send first go-dup-pub batch: %w", err)
	}
	if err := c.SignalWorkflow(ctx, workflowID, "", workflowstreams.PublishSignalName, dupBatch); err != nil {
		return fmt.Errorf("send duplicate go-dup-pub batch: %w", err)
	}

	// Also signal completion trigger so Blood workflow finishes cleanly after flushing.
	// Wait until offset reflects initialOffset + 2 (batch) + 1 (deduped signal) = +3.
	wantOffset := initialOffset + 3
	for {
		cur, oerr := ws.GetOffset(ctx)
		if oerr == nil && cur >= wantOffset {
			break
		}
		if ctx.Err() != nil {
			return fmt.Errorf("timed out waiting for blood stream offset >= %d (last=%d, err=%v)", wantOffset, cur, oerr)
		}
		time.Sleep(50 * time.Millisecond)
	}

	// Subscribe from offset 0 and verify Go decodes items produced by both Blood and Go.
	subCtx, subCancel := context.WithTimeout(ctx, 15*time.Second)
	defer subCancel()
	var seenLabels []string
	var lastOffset int64 = -1
	for item, serr := range topic.Subscribe(subCtx, 0) {
		if serr != nil {
			return fmt.Errorf("go subscribe to blood failed: %w", serr)
		}
		var ev interopEvent
		if err := dc.FromPayload(item.Data, &ev); err != nil {
			return fmt.Errorf("decode item at offset %d: %w", item.Offset, err)
		}
		if item.Offset <= lastOffset {
			return fmt.Errorf("non-monotonic offset %d after %d", item.Offset, lastOffset)
		}
		lastOffset = item.Offset
		seenLabels = append(seenLabels, ev.Label)
		if len(seenLabels) >= int(wantOffset) {
			break
		}
	}

	// Verify final offset did not count the duplicate while Blood worker is still active.
	finalOffset, err := ws.GetOffset(ctx)
	if err != nil {
		return fmt.Errorf("final GetOffset failed: %w", err)
	}
	if finalOffset != wantOffset {
		return fmt.Errorf("expected final offset %d (duplicate suppressed), got %d", wantOffset, finalOffset)
	}

	if err := c.SignalWorkflow(ctx, workflowID, "", "done", true); err != nil {
		return fmt.Errorf("signal done to blood workflow: %w", err)
	}

	var runResult string
	if err := c.GetWorkflow(ctx, workflowID, "").Get(ctx, &runResult); err != nil {
		return fmt.Errorf("await blood workflow completion: %w", err)
	}

	fmt.Printf("publish-to-blood ok: workflow=%s initial=%d final=%d labels=%s result=%s\n",
		workflowID, initialOffset, finalOffset, strings.Join(seenLabels, ","), runResult)
	return nil
}

func goStreamWorkflow(ctx workflow.Context, input goWorkflowInput) (string, error) {
	stream, err := workflowstreams.NewWorkflowStream(ctx, input.Prior)
	if err != nil {
		return "", err
	}
	topic := stream.Topic("events")
	log.Printf("goStreamWorkflow start generation=%d", input.Generation)
	if input.Generation == 0 {
		if err := topic.Publish(interopEvent{Kind: "go-wf", Seq: 1, Label: "run1-a"}); err != nil {
			return "", err
		}
		if err := topic.Publish(interopEvent{Kind: "go-wf", Seq: 2, Label: "run1-b"}); err != nil {
			return "", err
		}
		// Give Blood subscriber a moment to connect (or wait on a signal if sent).
		readyCh := workflow.GetSignalChannel(ctx, "rollover")
		var goAhead bool
		readyCh.Receive(ctx, &goAhead)

		return "", stream.NewContinueAsNewError(ctx, "GoStreamInteropWorkflow", func(state *workflowstreams.WorkflowStreamState) []any {
			return []any{goWorkflowInput{Generation: 1, Prior: state}}
		})
	}

	if err := topic.Publish(interopEvent{Kind: "go-wf", Seq: 3, Label: "run2-a"}); err != nil {
		return "", err
	}
	if err := topic.Publish(interopEvent{Kind: "go-wf", Seq: 4, Label: "run2-b"}); err != nil {
		return "", err
	}
	// Hold briefly until Blood signals finish so Run 2 delivers via live update before close.
	finishCh := workflow.GetSignalChannel(ctx, "finish")
	var done bool
	finishCh.Receive(ctx, &done)
	return "go-stream-complete", nil
}

func hostGoWorkflow(serverAddr, namespace, taskQueue, workflowID string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
	defer cancel()

	c, err := client.Dial(client.Options{
		HostPort:  serverAddr,
		Namespace: namespace,
	})
	if err != nil {
		return fmt.Errorf("dial temporal server: %w", err)
	}
	defer c.Close()

	w := worker.New(c, taskQueue, worker.Options{})
	w.RegisterWorkflowWithOptions(goStreamWorkflow, workflow.RegisterOptions{Name: "GoStreamInteropWorkflow"})

	if err := w.Start(); err != nil {
		return fmt.Errorf("start go worker: %w", err)
	}
	defer w.Stop()

	run, err := c.ExecuteWorkflow(ctx, client.StartWorkflowOptions{
		ID:        workflowID,
		TaskQueue: taskQueue,
	}, "GoStreamInteropWorkflow", goWorkflowInput{Generation: 0})
	if err != nil {
		return fmt.Errorf("start go workflow: %w", err)
	}
	log.Printf("started go workflow id=%s run_id=%s tq=%s", run.GetID(), run.GetRunID(), taskQueue)

	var result string
	if err := c.GetWorkflow(ctx, workflowID, "").Get(ctx, &result); err != nil {
		return fmt.Errorf("go workflow failed: %w", err)
	}
	fmt.Printf("host-go-workflow ok: workflow=%s result=%s\n", workflowID, result)
	_ = os.Stdout.Sync()

	// Keep the Go worker alive after workflow completion so the Blood subscriber
	// can execute its terminal poll query + Go v0.1.1 stream_offset fallback.
	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGTERM, syscall.SIGINT)
	select {
	case <-sigCh:
	case <-ctx.Done():
	}
	return nil
}

// Keep unused commonpb import referenced for explicit wire sanity checks.
var _ = (*commonpb.Payload)(nil)

func main() {
	mode := flag.String("mode", "", "dump-fixtures | publish-to-blood | host-go-workflow")
	server := flag.String("server", "127.0.0.1:7233", "Temporal server host:port")
	namespace := flag.String("namespace", "default", "Temporal namespace")
	taskQueue := flag.String("task-queue", "stream-interop-go", "Task queue for host-go-workflow")
	workflowID := flag.String("workflow-id", "stream-interop-wf", "Target workflow ID")
	topic := flag.String("topic", "events", "Topic name")
	flag.Parse()

	var err error
	switch *mode {
	case "dump-fixtures":
		err = dumpFixtures()
	case "publish-to-blood":
		err = publishToBlood(*server, *namespace, *workflowID, *topic)
	case "host-go-workflow":
		err = hostGoWorkflow(*server, *namespace, *taskQueue, *workflowID)
	default:
		fmt.Fprintf(os.Stderr, "unknown --mode %q (expected dump-fixtures, publish-to-blood, or host-go-workflow)\n", *mode)
		os.Exit(2)
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "error: %v\n", err)
		os.Exit(1)
	}
}
