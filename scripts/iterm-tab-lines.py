# Sets up the rich tab lines of an iTerm2 (3.7.10+) profile for Claude Code tabs:
#   1  the tab title
#   2  ctx 21% · 5h 9% (2h13m) · 7d 47% (3d4h)        \(user.ccLine)
#   3  ~/personal/nav (bold)  2.1.347 idle              \(user.ccPath), then the job and its status
# The values come from scripts/iterm-tab-vars.sh, called from Claude Code's statusline.
# Needs the iTerm2 Python API (Settings → General → Magic → Enable Python API).
#   uvx --from iterm2 python scripts/iterm-tab-lines.py ["Profile name"]   (default: "Default")
import json, sys, uuid
import iterm2

PROFILE = sys.argv[1] if len(sys.argv) > 1 else "Default"
USAGE = "\\(user.ccLine)"
JOB = ('<b>\\(iterm2.escape_html(string: user.ccPath?))</b>  \\(iterm2.escape_html(string: jobName?)) '
       '<font color="\\(statusColor)">\\(iterm2.escape_html(string: status?))</font>')
LINE = {"secondary": True, "bold": False, "italic": False, "truncation": "end", "collapse": True}


async def main(connection):
    for partial in await iterm2.PartialProfile.async_query(connection):
        if partial.name != PROFILE:
            continue
        profile = await partial.async_get_full_profile()
        lines = profile.all_properties.get("Tab Content Lines") or {}
        usage_id = next((k for k, v in lines.items() if k.startswith("custom.") and "user.ccLine" in v.get("text", "")),
                        "custom." + str(uuid.uuid4()).upper())
        lines[usage_id] = dict(LINE, text=USAGE, html=False)
        lines["builtin.job"] = dict(LINE, text=JOB, html=True)
        layout = [{"id": "builtin.title", "size": "regular"},
                  {"id": usage_id, "size": "small"},
                  {"id": "builtin.job", "size": "small"}]
        await profile._async_simple_set("Show Rich Tab Content", True)
        await profile._async_simple_set("Tab Content Layout", layout)
        await profile._async_simple_set("Tab Content Lines", lines)
        print(f"Profile {PROFILE!r}: " + json.dumps([s["id"] for s in layout]))
        return
    sys.exit(f"No iTerm2 profile named {PROFILE!r}")

iterm2.run_until_complete(main)
