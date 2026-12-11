package navcore

import "core:testing"
import "core:time"

// The list labels on calendar days (the test program's TZ is TEST_TZ, with daylight
// saving time): day, week, month, and year edges, a future day, and text that is not
// a date.
@(test)
test_date_relative :: proc(t: ^testing.T) {
	Case :: struct {
		day, today, want: string,
	}
	cases := []Case {
		{"2026-12-11", "2026-12-11", "today"},
		{"2026-12-10", "2026-12-11", "yesterday"},
		{"2026-12-09", "2026-12-11", "2 days ago"},
		{"2026-12-05", "2026-12-11", "6 days ago"},
		{"2026-12-04", "2026-12-11", "1 week ago"},
		{"2026-11-28", "2026-12-11", "1 week ago"},
		{"2026-11-27", "2026-12-11", "2 weeks ago"},
		{"2026-12-31", "2027-01-01", "yesterday"}, // across a year
		{"2024-02-28", "2024-03-01", "2 days ago"}, // a leap day between
		{"2026-03-31", "2026-04-30", "4 weeks ago"}, // not a whole month yet
		{"2026-02-28", "2026-03-28", "1 month ago"},
		{"2026-01-31", "2026-03-01", "1 month ago"},
		{"2026-06-11", "2026-12-11", "6 months ago"},
		{"2025-12-12", "2026-12-11", "11 months ago"},
		{"2025-12-11", "2026-12-11", "1 year ago"},
		{"2024-12-12", "2026-12-11", "1 year ago"},
		{"2019-05-01", "2026-12-11", "7 years ago"},
		{"2026-12-12", "2026-12-11", "2026-12-12"}, // after today: the date
	}
	for c in cases {
		testing.expectf(t, date_relative(date_day(c.day), date_day(c.today)) == c.want, "%s from %s: %q, want %q", c.day, c.today, date_relative(date_day(c.day), date_day(c.today)), c.want)
	}
	today := date_day("2026-12-11")
	for bad in ([]string{"", "soon", "2026-13-01", "2026-12-1x", "2026-12-02T10:00:00Z junk"}) {
		testing.expectf(t, date_day(bad) == DAY_UNKNOWN, "%q is not a date", bad)
		testing.expect_value(t, date_list(date_day(bad), today, "as given"), "as given")
	}
	testing.expect_value(t, date_relative(today, DAY_UNKNOWN), "")
}

// A time is counted on the local calendar: its offset applies, and daylight saving time
// moves the local midnight.
@(test)
test_date_local_day :: proc(t: ^testing.T) {
	Case :: struct {
		at, day: string,
	}
	cases := []Case {
		{"2026-12-10T23:30:00-03:00", "2026-12-10"}, // 21:30 in New York
		{"2026-12-11T04:59:59Z", "2026-12-10"}, // 23:59:59 EST
		{"2026-12-11T05:00:00Z", "2026-12-11"},
		{"2026-07-01T03:59:59Z", "2026-06-30"}, // 23:59:59 EDT
		{"2026-07-01T04:00:00Z", "2026-07-01"},
		{"2026-03-08T04:59:59Z", "2026-03-07"}, // the night the clocks go forward
		{"2026-03-08T06:30:00Z", "2026-03-08"},
		{"2026-11-01T03:59:59Z", "2026-10-31"}, // and back
		{"2026-11-02T04:30:00Z", "2026-11-01"},
		{"2026-11-02T05:00:00.250+00:00", "2026-11-02"},
		{"2026-12-02", "2026-12-02"}, // a date alone stays that date
	}
	for c in cases {
		testing.expectf(t, date_day(c.at) == date_day(c.day), "%s: %s, want %s", c.at, date_relative(date_day(c.at), date_day(c.day)), c.day)
	}
}

@(test)
test_date_exact :: proc(t: ^testing.T) {
	testing.expect_value(t, date_exact("2026-12-02T10:00:00Z"), "2026-12-02 10:00:00 UTC")
	testing.expect_value(t, date_exact("2027-01-15T22:30:00-03:00"), "2027-01-15 22:30:00 -03:00")
	testing.expect_value(t, date_exact("2026-11-27T19:18:23.5+00:00"), "2026-11-27 19:18:23 UTC")
	testing.expect_value(t, date_exact("2026-12-02"), "2026-12-02")
	testing.expect_value(t, date_exact("x\ny"), "x y")
}

// Today is read again after DATE_RECHECK, so a list drawn after midnight says so; the
// clock is not read for each row.
@(test)
test_date_today :: proc(t: ^testing.T) {
	@(static) clock: time.Time
	app: App
	app.dates.now = proc() -> time.Time {return clock}
	set :: proc(s: string) {
		clock, _, _ = time.rfc3339_to_time_and_offset(s)
	}
	set("2026-12-12T04:59:50Z") // 23:59:50 in New York
	commit := date_day("2026-12-11T15:00:00Z")
	testing.expect_value(t, date_relative(commit, date_today(&app)), "today")
	set("2026-12-12T05:00:10Z") // midnight passed 10 s ago: read 20 s ago
	testing.expect_value(t, date_relative(commit, date_today(&app)), "today")
	set("2026-12-12T05:00:30Z")
	testing.expect_value(t, date_relative(commit, date_today(&app)), "yesterday")
	set("2026-12-20T12:00:00Z") // back to the app days later
	testing.expect_value(t, date_relative(commit, date_today(&app)), "1 week ago")
	set("2026-12-19T12:00:00Z") // the clock went back
	testing.expect_value(t, date_relative(commit, date_today(&app)), "1 week ago")
	set("2026-12-15T12:00:00Z")
	testing.expect_value(t, date_relative(commit, date_today(&app)), "4 days ago")
}

// The offset counts the right way, and a fraction may come before it.
@(test)
test_date_parse_instant :: proc(t: ^testing.T) {
	testing.expect_value(t, date_day("2027-01-15T03:01:40-05:00"), date_day("2027-01-15"))
	testing.expect_value(t, date_day("2027-01-15T23:30:00+09:00"), date_day("2027-01-15")) // 09:30 in New York
	testing.expect_value(t, date_day("2027-01-16T00:30:00+09:00"), date_day("2027-01-15")) // 10:30 the day before
	testing.expect_value(t, date_day("2027-01-15T22:30:00-03:00"), date_day("2027-01-15")) // 20:30
	testing.expect_value(t, date_day("2027-01-15T23:30:00-03:00"), date_day("2027-01-15")) // 21:30
	testing.expect_value(t, date_day("2027-01-16T03:30:00-03:00"), date_day("2027-01-16")) // 01:30
	testing.expect_value(t, date_day("2027-01-16T01:30:00-03:00"), date_day("2027-01-15")) // 23:30
	testing.expect_value(t, date_day("2027-01-15T10:00:00+25:00"), DAY_UNKNOWN)
	testing.expect_value(t, date_day("2027-01-15T10:00:00"), DAY_UNKNOWN) // no zone: not an instant
}
