package patients

import (
	"reflect"
	"strings"
	"testing"
)

func TestParse(t *testing.T) {
	s, err := Parse(" checkout=shop ; payments=pay,billing,pay ;")
	if err != nil {
		t.Fatal(err)
	}
	want := Set{"checkout": {"shop"}, "payments": {"billing", "pay"}}
	if !reflect.DeepEqual(s, want) {
		t.Fatalf("got %v, want %v", s, want)
	}
	for _, bad := range []string{"", "checkout", "checkout=", "checkout=Shop", "a=x;a=y", "=shop", "checkout=shop,", "bad name=shop"} {
		if _, err := Parse(bad); err == nil {
			t.Errorf("%q: want an error", bad)
		}
	}
}

func TestAllowsAndResolve(t *testing.T) {
	s := Set{"checkout": {"shop"}, "payments": {"billing", "pay"}}
	cases := []struct {
		patient, ns string
		want        bool
	}{
		{"checkout", "shop", true},
		{"checkout", "pay", false},
		{"payments", "billing", true},
		{"intruder", "shop", false},
		{"", "shop", false},
	}
	for _, c := range cases {
		if got := s.Allows(c.patient, c.ns); got != c.want {
			t.Errorf("Allows(%q,%q) = %v", c.patient, c.ns, got)
		}
	}
	if ns, err := s.Resolve("checkout", ""); err != nil || ns != "shop" {
		t.Errorf("single namespace: %q %v", ns, err)
	}
	if _, err := s.Resolve("checkout", "pay"); err == nil {
		t.Error("a namespace outside the patient's must be refused")
	}
	if _, err := s.Resolve("payments", ""); err == nil {
		t.Error("a patient in several namespaces needs one named")
	}
	if ns, err := s.Resolve("payments", "pay"); err != nil || ns != "pay" {
		t.Errorf("named namespace: %q %v", ns, err)
	}
	if _, err := s.Resolve("intruder", ""); err == nil {
		t.Error("an unknown patient must be refused")
	}
}

func TestWatched(t *testing.T) {
	s, err := Parse("checkout=shop;payments=pay,billing;ledger=pay")
	if err != nil {
		t.Fatal(err)
	}
	if got := strings.Join(s.Watched(""), ","); got != "billing,pay,shop" {
		t.Errorf("all: %s", got)
	}
	if got := strings.Join(s.Watched("pay"), ","); got != "pay" {
		t.Errorf("one: %s", got)
	}
	if got := s.Watched("kube-system"); got != nil {
		t.Errorf("not a patient's: %v", got)
	}
}
