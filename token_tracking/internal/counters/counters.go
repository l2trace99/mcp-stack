package counters

const charsPerToken = 4

// Estimate converts a character count to an estimated token count.
// Uses the ~4 chars/token heuristic for English text.
func Estimate(chars int) int {
	if chars <= 0 {
		return 0
	}
	return (chars + charsPerToken - 1) / charsPerToken
}

// TotalTokens returns the best available total (actual if present, else estimated).
// actual == -1 means not available.
func TotalTokens(actualInput, actualOutput, estInput, estOutput int) int {
	in := actualInput
	if in < 0 {
		in = estInput
	}
	out := actualOutput
	if out < 0 {
		out = estOutput
	}
	return in + out
}
