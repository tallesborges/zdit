package navcore

import "core:fmt"
import "core:sys/posix"
import "core:time"

// Dates in lists (History, Branches, PRs, chat threads) say how many calendar days ago,
// in the local time zone: "today", "yesterday", "3 days ago", "2 weeks ago", "5 months
// ago", "2 years ago". Details (a commit's diff, a PR overview, a branch in the status
// bar) show the exact time as its source gives it (date_exact).
//
// A list reads each date into a Day once, when the list is read; a frame only compares
// that Day with today (date_today, which reads the local date again at most once per
// DATE_RECHECK). So drawing parses nothing, and the labels are right again shortly
// after midnight, at the next frame.

// A calendar day: days since 0000-03-01, so 0 is never a real date.
Day :: distinct i32
DAY_UNKNOWN :: Day(0)

DATE_RECHECK :: 30 * time.Second

Dates :: struct {
	today:   Day,
	checked: time.Time, // when today was read
	now:     proc() -> time.Time, // nil: the clock (tests set a fixed time)
}

// The local calendar day of an RFC 3339 time ("2026-12-02T10:00:00Z", git's %aI). A
// date alone ("2026-12-02") is that day: there is no time to move to another zone.
// DAY_UNKNOWN when it is neither.
date_day :: proc(s: string) -> Day {
	if len(s) == 10 {
		y, m, d, ok := date_ymd(s)
		return day_of(y, m, d) if ok else DAY_UNKNOWN
	}
	secs, _, ok := date_parse(s)
	if !ok {
		return DAY_UNKNOWN
	}
	return date_local_day(time.unix(secs, 0))
}

// The local calendar day of instant `t`.
date_local_day :: proc(t: time.Time) -> Day {
	secs := posix.time_t(time.to_unix_seconds(t))
	tm: posix.tm
	if posix.localtime_r(&secs, &tm) == nil {
		return DAY_UNKNOWN
	}
	return day_of(int(tm.tm_year) + 1900, int(tm.tm_mon) + 1, int(tm.tm_mday))
}

// Today's local calendar day, for the labels of one frame.
date_today :: proc(app: ^App) -> Day {
	d := &app.dates
	now := d.now() if d.now != nil else time.now()
	if since := time.diff(d.checked, now); d.today == DAY_UNKNOWN || since >= DATE_RECHECK || since < 0 {
		d.today = date_local_day(now)
		d.checked = now
	}
	return d.today
}

// How long ago `day` was, seen from `today`, in calendar days: a list's label. A day
// after today (a clock ahead) shows as its date. "" when either day is not known.
date_relative :: proc(day, today: Day) -> string {
	if day == DAY_UNKNOWN || today == DAY_UNKNOWN {
		return ""
	}
	n := int(today) - int(day)
	switch {
	case n < 0:
		y, m, d := day_ymd(day)
		return fmt.tprintf("%04d-%02d-%02d", y, m, d)
	case n == 0:
		return "today"
	case n == 1:
		return "yesterday"
	case n < 7:
		return fmt.tprintf("%d days ago", n)
	}
	y, m, d := day_ymd(day)
	ty, tm, td := day_ymd(today)
	months := (ty - y) * 12 + (tm - m) - (1 if td < d else 0)
	switch {
	case months < 1:
		return date_ago(n / 7, "week")
	case months < 12:
		return date_ago(months, "month")
	}
	return date_ago(months / 12, "year")
}

// A list's label: date_relative, or `fallback` when the day is not known.
date_list :: proc(day, today: Day, fallback: string) -> string {
	if s := date_relative(day, today); len(s) > 0 {
		return s
	}
	return fallback
}

// The exact time of an RFC 3339 text, in its own zone: "2026-12-02 10:00:00 UTC",
// "2027-01-15 03:00:01 -05:00". Any other text comes back as one clean line.
date_exact :: proc(s: string) -> string {
	_, zone, ok := date_parse(s)
	if !ok {
		return prs_clean_line(s, context.temp_allocator)
	}
	if zone == "Z" || zone == "z" || zone == "+00:00" {
		zone = "UTC"
	}
	return fmt.tprintf("%s %s %s", s[:10], s[11:19], zone)
}

// An RFC 3339 time, YYYY-MM-DDTHH:MM:SS[.fraction](Z|+HH:MM|-HH:MM): its Unix seconds
// and its zone text. Not core:time's rfc3339 procedures: in Odin 2026-09 they apply
// the offset with the wrong sign and reject a fraction followed by an offset.
@(private = "file")
date_parse :: proc(s: string) -> (secs: i64, zone: string, ok: bool) {
	if len(s) < 20 || (s[10] != 'T' && s[10] != 't' && s[10] != ' ') || s[13] != ':' || s[16] != ':' {
		return
	}
	y, m, d := date_ymd(s[:10]) or_return
	hh := date_num(s[11:13]) or_return
	mm := date_num(s[14:16]) or_return
	ss := date_num(s[17:19]) or_return
	if hh > 23 || mm > 59 || ss > 60 {
		return
	}
	zone = s[19:]
	if len(zone) > 1 && zone[0] == '.' {
		i := 1
		for i < len(zone) && zone[i] >= '0' && zone[i] <= '9' {
			i += 1
		}
		if i == 1 {
			return
		}
		zone = zone[i:]
	}
	off := 0
	switch {
	case zone == "Z" || zone == "z":
	case len(zone) == 6 && (zone[0] == '+' || zone[0] == '-') && zone[3] == ':':
		oh := date_num(zone[1:3]) or_return
		om := date_num(zone[4:6]) or_return
		if oh > 23 || om > 59 {
			return
		}
		off = (oh * 60 + om) * 60 * (-1 if zone[0] == '-' else 1)
	case:
		return
	}
	days := int(day_of(y, m, d)) - int(day_of(1970, 1, 1))
	return i64(days * 86400 + hh * 3600 + mm * 60 + ss - off), zone, true
}

@(private = "file")
date_ago :: proc(n: int, unit: string) -> string {
	return fmt.tprintf("%d %s%s ago", n, unit, "" if n == 1 else "s")
}

@(private = "file")
date_ymd :: proc(s: string) -> (y, m, d: int, ok: bool) {
	if len(s) != 10 || s[4] != '-' || s[7] != '-' {
		return
	}
	ok1, ok2, ok3: bool
	y, ok1 = date_num(s[:4])
	m, ok2 = date_num(s[5:7])
	d, ok3 = date_num(s[8:])
	ok = ok1 && ok2 && ok3 && m >= 1 && m <= 12 && d >= 1 && d <= 31
	return
}

@(private = "file")
date_num :: proc(s: string) -> (v: int, ok: bool) {
	for c in transmute([]u8)s {
		if c < '0' || c > '9' {
			return 0, false
		}
		v = v * 10 + int(c - '0')
	}
	return v, true
}

// Days from civil (Howard Hinnant's algorithm), counted from 0000-03-01.
@(private = "file")
day_of :: proc(y, m, d: int) -> Day {
	yy := y - (1 if m <= 2 else 0)
	era := (yy if yy >= 0 else yy - 399) / 400
	yoe := yy - era * 400
	doy := (153 * (m + (-3 if m > 2 else 9)) + 2) / 5 + d - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	return Day(era * 146097 + doe)
}

@(private = "file")
day_ymd :: proc(day: Day) -> (y, m, d: int) {
	z := int(day)
	era := (z if z >= 0 else z - 146096) / 146097
	doe := z - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	d = doy - (153 * mp + 2) / 5 + 1
	m = mp + (3 if mp < 10 else -9)
	y = yoe + era * 400 + (1 if m <= 2 else 0)
	return
}
