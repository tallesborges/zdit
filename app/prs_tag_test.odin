package main

import "core:testing"

import nav "../navcore"

// A PR row shows the draft state and GitHub's review decision apart: a draft that
// GitHub counts as approved shows both, not one hiding the other.
@(test)
test_prs_tag :: proc(t: ^testing.T) {
	Case :: struct {
		draft:    bool,
		decision: string,
		lead:     string,
		tag:      string,
		color:    Color,
	}
	cases := [?]Case {
		{false, "", "", "", {}},
		{false, "REVIEW_REQUIRED", "", "", {}},
		{false, "APPROVED", "", "approved", C_PR_APPROVED},
		{false, "CHANGES_REQUESTED", "", "changes", C_PR_CHANGES},
		{true, "", "", "draft", C_DIM},
		{true, "REVIEW_REQUIRED", "", "draft", C_DIM},
		{true, "APPROVED", "draft · ", "approved", C_PR_APPROVED},
		{true, "CHANGES_REQUESTED", "draft · ", "changes", C_PR_CHANGES},
	}
	for c in cases {
		lead, tag, color := prs_tag(nav.Prs_Item{draft = c.draft, review_decision = c.decision})
		testing.expectf(t, lead == c.lead && tag == c.tag && color == c.color, "draft %v %q: got %q %q %v", c.draft, c.decision, lead, tag, color)
	}
}
