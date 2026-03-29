package counters

import "testing"

func TestEstimate(t *testing.T) {
	cases := []struct {
		chars int
		want  int
	}{
		{0, 0},
		{-5, 0},
		{4, 1},
		{1, 1},
		{8, 2},
		{100, 25},
		{101, 26}, // rounds up
	}
	for _, c := range cases {
		got := Estimate(c.chars)
		if got != c.want {
			t.Errorf("Estimate(%d) = %d, want %d", c.chars, got, c.want)
		}
	}
}

func TestTotalTokens(t *testing.T) {
	// actual available
	got := TotalTokens(100, 50, 90, 40)
	if got != 150 {
		t.Errorf("want 150, got %d", got)
	}
	// actual not available (-1)
	got = TotalTokens(-1, -1, 90, 40)
	if got != 130 {
		t.Errorf("want 130, got %d", got)
	}
	// mixed
	got = TotalTokens(100, -1, 90, 40)
	if got != 140 {
		t.Errorf("want 140, got %d", got)
	}
}
