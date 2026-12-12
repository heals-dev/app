// Package patients is heal-k8s's map of which namespaces each patient may
// live in. The heals.dev/patient label alone proves nothing: anyone who can
// create a pod in any watched namespace can set it. So a symptom counts, and
// a remedy may act, only for a configured patient in one of its namespaces.
package patients

import (
	"fmt"
	"regexp"
	"slices"
	"sort"
	"strings"
)

// Set maps each patient to the namespaces it may live in.
type Set map[string][]string

// dns1123 is the form of a Kubernetes namespace and of a label value we accept
// as a patient name.
var (
	namespaceRe = regexp.MustCompile(`^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$`)
	patientRe   = regexp.MustCompile(`^[A-Za-z0-9]([-A-Za-z0-9_.]{0,61}[A-Za-z0-9])?$`)
)

// Parse reads "patient=ns[,ns...];patient=ns..." as given to --patients, for
// example "checkout=shop;payments=pay,billing". Every entry needs at least one
// namespace; a patient may appear once.
func Parse(spec string) (Set, error) {
	out := Set{}
	for _, entry := range strings.Split(spec, ";") {
		entry = strings.TrimSpace(entry)
		if entry == "" {
			continue
		}
		name, list, ok := strings.Cut(entry, "=")
		name = strings.TrimSpace(name)
		if !ok || !patientRe.MatchString(name) {
			return nil, fmt.Errorf("patients: %q is not patient=namespace[,namespace...]", entry)
		}
		if _, dup := out[name]; dup {
			return nil, fmt.Errorf("patients: %q appears twice", name)
		}
		var nss []string
		for _, ns := range strings.Split(list, ",") {
			ns = strings.TrimSpace(ns)
			if !namespaceRe.MatchString(ns) {
				return nil, fmt.Errorf("patients: %q: bad namespace %q", name, ns)
			}
			if !slices.Contains(nss, ns) {
				nss = append(nss, ns)
			}
		}
		sort.Strings(nss)
		out[name] = nss
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("patients: none configured")
	}
	return out, nil
}

// Allows reports whether patient is configured and may live in namespace.
func (s Set) Allows(patient, namespace string) bool {
	return slices.Contains(s[patient], namespace)
}

// Known reports whether patient is configured.
func (s Set) Known(patient string) bool {
	_, ok := s[patient]
	return ok
}

// Namespaces returns the patient's namespaces, sorted; nil when unknown.
func (s Set) Namespaces(patient string) []string {
	return s[patient]
}

// Watched is the namespaces heal-k8s watches: every patient's, sorted and
// once each; when only is not "", just only if it is one of them. Nil means
// none.
func (s Set) Watched(only string) []string {
	var out []string
	for _, nss := range s {
		for _, ns := range nss {
			if !slices.Contains(out, ns) && (only == "" || ns == only) {
				out = append(out, ns)
			}
		}
	}
	sort.Strings(out)
	return out
}

// Resolve picks the namespace a remedy acts in: the requested one, which must
// be one of the patient's, or the patient's only namespace when none is
// requested. A patient in several namespaces needs one named.
func (s Set) Resolve(patient, requested string) (string, error) {
	nss := s[patient]
	switch {
	case len(nss) == 0:
		return "", fmt.Errorf("patient %q is not configured on this operator", patient)
	case requested != "":
		if !slices.Contains(nss, requested) {
			return "", fmt.Errorf("namespace %q is not one of patient %q's (%s)", requested, patient, strings.Join(nss, ","))
		}
		return requested, nil
	case len(nss) == 1:
		return nss[0], nil
	}
	return "", fmt.Errorf("patient %q spans namespaces %s: give params.namespace", patient, strings.Join(nss, ","))
}
