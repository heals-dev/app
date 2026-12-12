package probelink

import (
	"strings"
	"unicode/utf8"

	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/reflect/protoreflect"
)

// validUTF8 returns m, or a copy of it with every string (fields, list
// items, map keys and values, nested messages, Struct data) made valid
// UTF-8, invalid bytes and NUL becoming U+FFFD, and data nested deeper than
// MaxDataDepth (Structs and lists) cut, as the SDKs clean their signals.
// proto3 refuses to marshal a string that isn't UTF-8, and one such signal
// would make every batch it sits in fail to send, for good.
func validUTF8[M proto.Message](m M) M {
	if !walk(m.ProtoReflect(), 0, false) {
		return m
	}
	c := proto.Clone(m).(M)
	walk(c.ProtoReflect(), 0, true)
	return c
}

func badString(s string) bool { return !utf8.ValidString(s) || strings.IndexByte(s, 0) >= 0 }

func cleanString(s string) string {
	if !badString(s) {
		return s
	}
	return strings.ReplaceAll(strings.ToValidUTF8(s, "�"), "\x00", "�")
}

// nests says whether a message is a level of data nesting.
func nests(m protoreflect.Message) bool {
	switch m.Descriptor().FullName() {
	case "google.protobuf.Struct", "google.protobuf.ListValue":
		return true
	}
	return false
}

// walk reports whether m needs cleaning; with fix it cleans m in place.
func walk(m protoreflect.Message, depth int, fix bool) bool {
	if nests(m) {
		depth++
		if depth > MaxDataDepth {
			// Too deep: cut, left empty.
			dirty := hasFields(m)
			if fix {
				var fds []protoreflect.FieldDescriptor
				m.Range(func(fd protoreflect.FieldDescriptor, _ protoreflect.Value) bool {
					fds = append(fds, fd)
					return true
				})
				for _, fd := range fds {
					m.Clear(fd)
				}
			}
			return dirty
		}
	}
	dirty := false
	// Singular fields are set after the Range, which mustn't see them change.
	type set struct {
		fd protoreflect.FieldDescriptor
		v  protoreflect.Value
	}
	var sets []set
	m.Range(func(fd protoreflect.FieldDescriptor, v protoreflect.Value) bool {
		switch {
		case fd.IsList():
			l := v.List()
			for i := 0; i < l.Len(); i++ {
				nv, d := value(fd, l.Get(i), depth, fix)
				if d && fix {
					l.Set(i, nv)
				}
				dirty = dirty || d
			}
		case fd.IsMap():
			mp := v.Map()
			type entry struct{ k, v protoreflect.Value }
			var entries []entry
			mp.Range(func(k protoreflect.MapKey, val protoreflect.Value) bool {
				entries = append(entries, entry{k.Value(), val})
				return true
			})
			for _, e := range entries {
				key, kd := e.k, false
				if fd.MapKey().Kind() == protoreflect.StringKind && badString(key.String()) {
					kd = true
					if fix {
						mp.Clear(key.MapKey())
						key = protoreflect.ValueOfString(cleanString(key.String()))
					}
				}
				nv, vd := value(fd.MapValue(), e.v, depth, fix)
				if fix && (kd || vd) {
					mp.Set(key.MapKey(), nv)
				}
				dirty = dirty || kd || vd
			}
		default:
			nv, d := value(fd, v, depth, fix)
			if d && fix {
				sets = append(sets, set{fd, nv})
			}
			dirty = dirty || d
		}
		return true
	})
	for _, x := range sets {
		m.Set(x.fd, x.v)
	}
	return dirty
}

func hasFields(m protoreflect.Message) bool {
	has := false
	m.Range(func(protoreflect.FieldDescriptor, protoreflect.Value) bool {
		has = true
		return false
	})
	return has
}

func value(fd protoreflect.FieldDescriptor, v protoreflect.Value, depth int, fix bool) (protoreflect.Value, bool) {
	switch fd.Kind() {
	case protoreflect.StringKind:
		if badString(v.String()) {
			return protoreflect.ValueOfString(cleanString(v.String())), true
		}
	case protoreflect.MessageKind, protoreflect.GroupKind:
		return v, walk(v.Message(), depth, fix)
	}
	return v, false
}
