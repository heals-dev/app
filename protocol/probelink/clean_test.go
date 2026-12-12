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

// NUL becomes U+FFFD, and data nested deeper than MaxDataDepth is cut.
func TestNULAndDeepDataAreCleaned(t *testing.T) {
	var deep any = "bottom"
	for i := 0; i < MaxDataDepth+4; i++ {
		deep = map[string]any{"d": deep}
	}
	data, err := structpb.NewStruct(map[string]any{"n": "a\x00b", "deep": deep})
	if err != nil {
		t.Fatal(err)
	}
	in := &healsv1.Signal{Id: "x", Source: "s\x00", Data: data}
	out := validUTF8(in)
	if out == in {
		t.Fatal("not cleaned")
	}
	if out.GetSource() != "s�" || out.GetData().GetFields()["n"].GetStringValue() != "a�b" {
		t.Errorf("NUL: %q %v", out.GetSource(), out.GetData().GetFields()["n"])
	}
	depth := 1 // the data Struct itself
	v := out.GetData().GetFields()["deep"]
	for v.GetStructValue() != nil && len(v.GetStructValue().GetFields()) > 0 {
		depth++
		v = v.GetStructValue().GetFields()["d"]
	}
	if depth != MaxDataDepth {
		t.Errorf("data kept %d levels, want %d", depth, MaxDataDepth)
	}
	// Within the bound nothing is cut.
	ok, _ := structpb.NewStruct(map[string]any{"a": map[string]any{"b": "c"}})
	sig := &healsv1.Signal{Id: "ok", Data: ok}
	if validUTF8(sig) != sig {
		t.Error("a clean signal was copied")
	}
}
