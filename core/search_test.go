package chriscord

import "testing"

func TestSearchMatching(t *testing.T) {
	m := message{Content: "Héllo there, Wörld! see https://x.test", E2EE: "ok",
		Attachments: []attachment{{Name: "Beach Trip.jpg", Mime: "image/jpeg"}}}
	for _, c := range []struct {
		q    string
		has  []string
		want bool
	}{
		{"hello world", nil, true},     // accents and case don't matter
		{"wor", nil, false},            // whole words only
		{`"there world"`, nil, true},   // a phrase, in a row (punctuation between is fine)
		{`"world there"`, nil, false},  // …but in order
		{"beach", nil, true},           // attachment names count
		{"", []string{"image"}, true},  // has:image
		{"", []string{"video"}, false}, //
		{"hello", []string{"link"}, true},
	} {
		if got := parseQuery(c.q).matches(m, c.has); got != c.want {
			t.Errorf("%q has %v: got %v", c.q, c.has, got)
		}
	}
	if parseQuery("x").matches(message{Content: "x", E2EE: "locked"}, nil) {
		t.Error("a locked message matched")
	}
}
