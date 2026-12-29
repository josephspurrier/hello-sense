package push

import "testing"

func TestAlertPayload(t *testing.T) {
	for _, c := range []struct {
		name  string
		alert Alert
		want  string
	}{
		{"with a destination", Alert{"T", "B", "sleep_score", "2026-12-28"},
			`{"aps":{"alert":{"body":"B","title":"T"},"sound":"default"},"hlo-detail":"2026-12-28","hlo-type":"sleep_score"}`},
		{"without one", Alert{Title: "T", Body: "B"},
			`{"aps":{"alert":{"body":"B","title":"T"},"sound":"default"}}`},
	} {
		got, err := c.alert.payload()
		if err != nil || string(got) != c.want {
			t.Errorf("%s: got %s, %v; want %s", c.name, got, err, c.want)
		}
	}
}
