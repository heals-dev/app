package probelink

import (
	"strings"
	"unicode/utf8"

	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/reflect/protoreflect"
)

// validUTF8 returns m, or a copy of it with every string (fields, list
// items, map keys and values, nested messages, Struct data) made valid
// UTF-8, invalid bytes becoming U+FFFD, as the Go SDK cleans its signals.
// proto3 refuses to marshal a string that isn't UTF-8, and one such signal
// would make every batch it sits in fail to send, for good.
func validUTF8[M proto.Message](m M) M {
	if _, err := proto.Marshal(m); err == nil {
		return m
	}
	c := proto.Clone(m).(M)
	cleanMessage(c.ProtoReflect())
	return c
}

func cleanString(s string) string {
	if utf8.ValidString(s) {
		return s
	}
	return strings.ToValidUTF8(s, "�")
}

func cleanMessage(m protoreflect.Message) {
	m.Range(func(fd protoreflect.FieldDescriptor, v protoreflect.Value) bool {
		switch {
		case fd.IsList():
			l := v.List()
			for i := 0; i < l.Len(); i++ {
				l.Set(i, cleanValue(fd, l.Get(i)))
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
				key := e.k
				if fd.MapKey().Kind() == protoreflect.StringKind {
					if s := cleanString(key.String()); s != key.String() {
						mp.Clear(key.MapKey())
						key = protoreflect.ValueOfString(s)
					}
				}
				mp.Set(key.MapKey(), cleanValue(fd.MapValue(), e.v))
			}
		default:
			m.Set(fd, cleanValue(fd, v))
		}
		return true
	})
}

func cleanValue(fd protoreflect.FieldDescriptor, v protoreflect.Value) protoreflect.Value {
	switch fd.Kind() {
	case protoreflect.StringKind:
		return protoreflect.ValueOfString(cleanString(v.String()))
	case protoreflect.MessageKind, protoreflect.GroupKind:
		cleanMessage(v.Message())
	}
	return v
}
