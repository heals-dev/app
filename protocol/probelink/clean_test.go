package probelink

import (
	"context"
	"testing"

	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/types/known/structpb"
)

func badSignal(t *testing.T) *healsv1.Signal {
	t.Helper()
	data := &structpb.Struct{Fields: map[string]*structpb.Value{
		"ok":         structpb.NewStringValue("fine"),
		"bad\xffkey": structpb.NewStringValue("v"),
		"nested": structpb.NewListValue(&structpb.ListValue{Values: []*structpb.Value{
			structpb.NewStringValue("x\xc3"),
		}}),
	}}
	return &healsv1.Signal{Id: "bad", Patient: "checkout", Source: "pod/\xff", Subject: "a\xfeb", Data: data}
}

// A signal with invalid UTF-8 is buffered as a cleaned copy: it encodes, so
// the batch it goes in can be sent, and the caller's signal is left alone.
func TestInvalidUTF8IsCleanedWhenEnqueued(t *testing.T) {
	l := New(testConfig("127.0.0.1:1"))
	in := badSignal(t)
	if _, err := proto.Marshal(in); err == nil {
		t.Fatal("test signal should not encode as it is")
	}
	l.Enqueue(in)
	batch, _ := l.take(10)
	if len(batch) != 1 {
		t.Fatalf("take: %v", batch)
	}
	s := batch[0]
	if _, err := proto.Marshal(&healsv1.SignalBatch{Signals: batch}); err != nil {
		t.Fatalf("cleaned batch does not encode: %v", err)
	}
	if s.GetSource() != "pod/�" || s.GetSubject() != "a�b" {
		t.Errorf("strings: %q %q", s.GetSource(), s.GetSubject())
	}
	f := s.GetData().GetFields()
	if f["ok"].GetStringValue() != "fine" || f["bad�key"].GetStringValue() != "v" {
		t.Errorf("data: %v", f)
	}
	if got := f["nested"].GetListValue().GetValues()[0].GetStringValue(); got != "x�" {
		t.Errorf("nested: %q", got)
	}
	if in.GetSource() != "pod/\xff" {
		t.Error("the caller's signal was changed")
	}
	// A valid signal is buffered as it is, not copied.
	ok := sig("ok")
	l.Enqueue(ok)
	if batch, _ := l.take(10); len(batch) != 1 || batch[0] != ok {
		t.Error("a valid signal was copied")
	}
}

// End to end: the healer gets the bad signal (cleaned) and the ones after it.
func TestASignalWithInvalidUTF8NeverWedgesTheLink(t *testing.T) {
	f, addr, _ := startHealer(t, "", false)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	l := New(testConfig(addr))
	go l.Run(ctx)
	next(t, f, isHello)
	waitStatus(t, l, "ready")

	l.Enqueue(badSignal(t))
	l.Enqueue(sig("after"))
	var ids []string
	for len(ids) < 2 {
		for _, s := range next(t, f, isBatch).GetSignals().GetSignals() {
			ids = append(ids, s.GetId())
		}
	}
	if ids[0] != "bad" || ids[1] != "after" {
		t.Errorf("delivered: %v", ids)
	}
}
