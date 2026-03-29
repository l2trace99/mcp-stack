package graphs

import (
	"database/sql"
	"fmt"
	"io"
	"time"
)

const (
	svgWidth  = 800
	svgHeight = 300
	padLeft   = 60
	padRight  = 20
	padTop    = 20
	padBottom = 40
	barGap    = 2
)

type dayPoint struct {
	day   string
	total int64
}

// TokensOverTime writes an SVG bar chart of daily total tokens to w.
// days <= 0 means last 30 days.
func TokensOverTime(db *sql.DB, w io.Writer, days int, project string) error {
	if days <= 0 {
		days = 30
	}
	cutoff := time.Now().UTC().AddDate(0, 0, -days).Format("2006-01-02")

	args := []any{cutoff}
	where := "WHERE day >= ?"
	if project != "" {
		where += " AND project_name = ?"
		args = append(args, project)
	}

	q := fmt.Sprintf(`SELECT day, SUM(total_input+total_output) FROM daily_summary %s GROUP BY day ORDER BY day`, where)
	rows, err := db.Query(q, args...)
	if err != nil {
		return err
	}
	defer rows.Close()

	var pts []dayPoint
	for rows.Next() {
		var p dayPoint
		if err := rows.Scan(&p.day, &p.total); err != nil {
			return err
		}
		pts = append(pts, p)
	}
	if err := rows.Err(); err != nil {
		return err
	}

	if len(pts) == 0 {
		fmt.Fprintf(w, `<svg xmlns="http://www.w3.org/2000/svg" width="%d" height="%d">`, svgWidth, svgHeight)
		fmt.Fprintf(w, `<text x="%d" y="%d" font-size="14" fill="#888">No data</text></svg>`, svgWidth/2, svgHeight/2)
		return nil
	}

	// Find max
	var maxVal int64
	for _, p := range pts {
		if p.total > maxVal {
			maxVal = p.total
		}
	}
	if maxVal == 0 {
		maxVal = 1
	}

	chartW := svgWidth - padLeft - padRight
	chartH := svgHeight - padTop - padBottom
	barW := float64(chartW)/float64(len(pts)) - barGap

	fmt.Fprintf(w, `<svg xmlns="http://www.w3.org/2000/svg" width="%d" height="%d">`, svgWidth, svgHeight)
	fmt.Fprintf(w, `<style>text{font-family:monospace;font-size:10px;fill:#333}</style>`)

	// Axes
	fmt.Fprintf(w, `<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="#ccc"/>`,
		padLeft, padTop, padLeft, padTop+chartH)
	fmt.Fprintf(w, `<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="#ccc"/>`,
		padLeft, padTop+chartH, padLeft+chartW, padTop+chartH)

	// Y-axis label
	fmt.Fprintf(w, `<text x="5" y="%d" transform="rotate(-90,%d,%d)">tokens</text>`,
		padTop+chartH/2, 5, padTop+chartH/2)

	// Bars
	for i, p := range pts {
		x := float64(padLeft) + float64(i)*(barW+barGap)
		barH := float64(chartH) * float64(p.total) / float64(maxVal)
		y := float64(padTop) + float64(chartH) - barH
		fmt.Fprintf(w, `<rect x="%.1f" y="%.1f" width="%.1f" height="%.1f" fill="#4e79a7" opacity="0.8"/>`,
			x, y, barW, barH)
		// X-axis tick for first/last/every 7th
		if i == 0 || i == len(pts)-1 || i%7 == 0 {
			label := p.day
			if len(label) >= 10 {
				label = label[5:10] // MM-DD
			}
			fmt.Fprintf(w, `<text x="%.1f" y="%d" text-anchor="middle">%s</text>`,
				x+barW/2, padTop+chartH+14, label)
		}
	}

	// Max value label
	fmt.Fprintf(w, `<text x="%d" y="%d">%d</text>`, padLeft+2, padTop+10, maxVal)

	fmt.Fprint(w, `</svg>`)
	return nil
}
