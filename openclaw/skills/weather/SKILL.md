---
name: weather
description: "Get current weather and forecasts via wttr.in. Use when: user asks about weather, temperature, or forecasts for any location. NOT for: historical weather data, severe weather alerts, or detailed meteorological analysis. No API key needed."
homepage: https://wttr.in/:help
metadata:
  {
    "openclaw":
      {
        "emoji": "☔",
        "requires": { "bins": ["curl"] }
      }
  }
---

# Weather Skill (OpenDeclawed override)

Get current weather conditions and forecasts. **This file is an OpenDeclawed
workspace override that replaces the bundled OpenClaw weather skill because
the bundled version calls `curl wttr.in/...` which defaults to HTTP on port
80, and the egress firewall blocks outbound port 80 from the gateway
container — only 443 is allowed. Every request from the bundled skill fails
with a connection timeout. This workspace-level override is loaded first per
OpenClaw's skill lookup order and forces HTTPS.**

## When to Use

✅ **USE this skill when:**

- "What's the weather?"
- "Will it rain today/tomorrow?"
- "Temperature in [city]"
- "Weather forecast for the week"
- Travel planning weather checks

## When NOT to Use

❌ **DON'T use this skill when:**

- Historical weather data → use weather archives/APIs
- Climate analysis or trends → use specialized data sources
- Severe weather alerts → check official NWS / BOM sources
- Aviation/marine weather → use specialized services (METAR, etc.)

## Location

Always include a city, region, or airport code in weather queries. URL-encode
spaces as `+` (e.g. `New+York`).

## Commands — IMPORTANT: use https:// explicitly

**Every `curl` call in this skill MUST use `https://wttr.in/...` — not the
bare `wttr.in/...` form and not `http://`. HTTP (port 80) is blocked by the
stack's egress firewall; HTTPS (port 443) is allowed.**

### Current weather — one-line summary

```bash
curl -sS "https://wttr.in/London?format=3"
```

### Current weather — three-line compact

```bash
curl -sS "https://wttr.in/London?format=%l:+%c+%t+%h+%w"
```

Format specifiers: `%l` location, `%c` condition icon, `%t` temperature,
`%h` humidity, `%w` wind.

### Forecast — three days, ANSI output

```bash
curl -sS "https://wttr.in/London?T" | head -40
```

The `?T` suppresses ANSI colour codes which you should pass through to the
user as plain text. Trim to the top ~40 lines so the reply fits in a
Telegram message.

### Moon phase

```bash
curl -sS "https://wttr.in/moon"
```

## Notes

- No API key required, no rate limits you'll hit in normal use.
- If HTTPS ever stops working, the first thing to check is the
  `opendeclawed-egress-firewall` container's rules for the gateway —
  HTTP (port 80) is deliberately blocked and the bundled skill's plain
  `curl wttr.in/...` form will trip it.
- URL-encode spaces in city names as `+` or `%20`.
