package reports

import (
	"database/sql"
	"fmt"
	"io"
	"text/tabwriter"
	"time"
)

// DailyRow is one row from the daily_summary view.
type DailyRow struct {
	Day          string
	MachineID    string
	ProjectName  string
	Model        string
	Events       int
	TotalInput   int64
	TotalOutput  int64
	TotalCache   int64
}

// Summary prints a human-readable usage table to w.
// days <= 0 means all time.
func Summary(db *sql.DB, w io.Writer, days int, project, machine string) error {
	args := []any{}
	where := "WHERE 1=1"
	if days > 0 {
		cutoff := time.Now().UTC().AddDate(0, 0, -days).Format("2006-01-02")
		where += " AND day >= ?"
		args = append(args, cutoff)
	}
	if project != "" {
		where += " AND project_name = ?"
		args = append(args, project)
	}
	if machine != "" {
		where += " AND machine_id = ?"
		args = append(args, machine)
	}

	q := fmt.Sprintf(`SELECT day, machine_id, project_name, model,
		events, total_input, total_output,
		(total_cache_read + total_cache_write) AS total_cache
		FROM daily_summary %s ORDER BY day DESC`, where)

	rows, err := db.Query(q, args...)
	if err != nil {
		return err
	}
	defer rows.Close()

	tw := tabwriter.NewWriter(w, 0, 0, 2, ' ', 0)
	fmt.Fprintln(tw, "DAY\tMACHINE\tPROJECT\tMODEL\tEVENTS\tINPUT\tOUTPUT\tCACHE")
	for rows.Next() {
		var r DailyRow
		if err := rows.Scan(&r.Day, &r.MachineID, &r.ProjectName, &r.Model,
			&r.Events, &r.TotalInput, &r.TotalOutput, &r.TotalCache); err != nil {
			return err
		}
		fmt.Fprintf(tw, "%s\t%s\t%s\t%s\t%d\t%d\t%d\t%d\n",
			r.Day, r.MachineID, r.ProjectName, r.Model,
			r.Events, r.TotalInput, r.TotalOutput, r.TotalCache)
	}
	tw.Flush()
	return rows.Err()
}

// TotalsRow holds per-project totals.
type TotalsRow struct {
	ProjectName string
	Events      int64
	TotalInput  int64
	TotalOutput int64
}

// Compare prints cross-project totals for the given window.
func Compare(db *sql.DB, w io.Writer, days int) error {
	args := []any{}
	where := "WHERE 1=1"
	if days > 0 {
		cutoff := time.Now().UTC().AddDate(0, 0, -days).Format("2006-01-02")
		where += " AND day >= ?"
		args = append(args, cutoff)
	}

	q := fmt.Sprintf(`SELECT project_name,
		SUM(events) AS events,
		SUM(total_input) AS total_input,
		SUM(total_output) AS total_output
		FROM daily_summary %s GROUP BY project_name ORDER BY total_input+total_output DESC`, where)

	rows, err := db.Query(q, args...)
	if err != nil {
		return err
	}
	defer rows.Close()

	tw := tabwriter.NewWriter(w, 0, 0, 2, ' ', 0)
	fmt.Fprintln(tw, "PROJECT\tEVENTS\tINPUT\tOUTPUT\tTOTAL")
	for rows.Next() {
		var r TotalsRow
		if err := rows.Scan(&r.ProjectName, &r.Events, &r.TotalInput, &r.TotalOutput); err != nil {
			return err
		}
		fmt.Fprintf(tw, "%s\t%d\t%d\t%d\t%d\n",
			r.ProjectName, r.Events, r.TotalInput, r.TotalOutput, r.TotalInput+r.TotalOutput)
	}
	tw.Flush()
	return rows.Err()
}

// Status prints a one-line summary of recent activity.
func Status(db *sql.DB, w io.Writer) error {
	var total int64
	var lastEvent sql.NullString
	err := db.QueryRow(`SELECT COUNT(*), MAX(created_at) FROM usage_events`).Scan(&total, &lastEvent)
	if err != nil {
		return err
	}
	last := "never"
	if lastEvent.Valid {
		last = lastEvent.String
	}
	fmt.Fprintf(w, "Total events: %d\nLast event:   %s\n", total, last)
	return nil
}
