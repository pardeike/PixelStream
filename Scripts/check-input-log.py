#!/usr/bin/env python3
"""Checks the host's input log of one run of the receiver app's UI tests. Each launch of the app is one test, in the order of the test names."""
import re
import sys

segments = []
for line in open(sys.argv[1], errors="replace"):
    if "event: client drawable" in line:
        segments.append([])
    elif "event: input " in line and segments:
        segments[-1].append(line.split("event: input ", 1)[1].strip())

failures = []


def check(test, condition, message):
    if not condition:
        failures.append(f"{test}: {message}")


def pointers(events):
    """(x, y, buttons, clicks) of every pointer event."""
    out = []
    for event in events:
        match = re.fullmatch(r"pointer (\S+) (\S+) buttons (\d+) clicks (\d+)", event)
        if match:
            out.append((float(match[1]), float(match[2]), int(match[3]), int(match[4])))
    return out


def presses(events):
    """One entry per button press: (button, clicks, x and y at the press, x and y at the release, the positions while it was down)."""
    out, held, last = [], None, 0
    for x, y, buttons, clicks in pointers(events):
        if buttons and not last:
            held = {"button": buttons, "clicks": clicks, "down": (x, y), "path": [(x, y)], "up": None}
        elif buttons and held:
            held["path"].append((x, y))
        elif not buttons and held:
            held["up"] = (x, y)
            out.append(held)
            held = None
        last = buttons
    if held:
        out.append(held)
    return out


def scrolls(events):
    out = []
    for event in events:
        match = re.fullmatch(r"scroll (\S+) (\S+) (\S+) (\S+)", event)
        if match:
            out.append(tuple(float(match[i]) for i in range(1, 5)))
    return out


def keys(events):
    return [event for event in events if event.startswith(("key ", "text "))]


def near(value, target, tolerance):
    return abs(value - target) <= tolerance


names = ["direct tap", "direct double tap", "direct held finger drags", "direct moving finger scrolls", "direct two fingers", "trackpad", "on-screen keyboard", "physical keys"]
check("run", len(segments) == len(names), f"{len(segments)} app launches in the log, expected {len(names)}")
segments += [[] for _ in range(len(names) - len(segments))]

events = segments[0]
taps = presses(events)
check(names[0], len(taps) == 1 and taps[0]["button"] == 1 and taps[0]["clicks"] == 1 and taps[0]["up"] is not None, f"expected one primary click, got {taps}")
if taps:
    check(names[0], near(taps[0]["down"][0], 0.25, 0.03) and near(taps[0]["down"][1], 0.25, 0.05), f"click at {taps[0]['down']}, expected 0.25, 0.25")
check(names[0], not scrolls(events), "a tap must not scroll")

taps = presses(segments[1])
check(names[1], [tap["clicks"] for tap in taps] == [1, 2], f"expected click counts 1 and 2, got {[tap['clicks'] for tap in taps]}")
if len(taps) == 2:
    check(names[1], taps[0]["down"] == taps[1]["down"], f"the second click is at {taps[1]['down']}, the first at {taps[0]['down']}")
    check(names[1], near(taps[0]["down"][0], 0.75, 0.03) and near(taps[0]["down"][1], 0.25, 0.05), f"click at {taps[0]['down']}, expected 0.75, 0.25")

events = segments[2]
drags = presses(events)
check(names[2], len(drags) == 1 and drags[0]["button"] == 1 and drags[0]["up"] is not None, f"expected one held drag, got {len(drags)} presses")
if drags:
    check(names[2], near(drags[0]["down"][0], 0.25, 0.03) and near(drags[0]["down"][1], 0.5, 0.05), f"drag starts at {drags[0]['down']}, expected 0.25, 0.5")
    if drags[0]["up"]:
        check(names[2], near(drags[0]["up"][0], 0.75, 0.05) and near(drags[0]["up"][1], 0.5, 0.05), f"drag ends at {drags[0]['up']}, expected 0.75, 0.5")
    check(names[2], len(drags[0]["path"]) > 5, f"only {len(drags[0]['path'])} positions while the button was down")
check(names[2], "holding" in events, "no holding event while the button was down")
check(names[2], not scrolls(events), "a held finger must not scroll")

events = segments[3]
moved = scrolls(events)
check(names[3], not presses(events), "a moving finger must not press a button")
check(names[3], len(moved) > 3, f"only {len(moved)} scroll events")
if moved:
    total = sum(entry[3] for entry in moved)
    check(names[3], 600 <= total <= 810, f"scrolled {total:.0f} pixels down, expected about 745 of the 800 that the finger moved")
    check(names[3], abs(sum(entry[2] for entry in moved)) < 40, "scrolled sideways")
    check(names[3], near(moved[0][0], 0.5, 0.03) and near(moved[0][1], 0.3, 0.05), f"scroll at {moved[0][:2]}, expected 0.5, 0.3")

events = segments[4]
taps = presses(events)
check(names[4], len(taps) == 2, f"expected a secondary click and a primary click, got {len(taps)} presses")
if len(taps) == 2:
    check(names[4], taps[0]["button"] == 2 and near(taps[0]["down"][0], 0.5, 0.05) and near(taps[0]["down"][1], 0.5, 0.08), f"secondary click: {taps[0]}")
    check(names[4], taps[1]["button"] == 1 and 0.29 <= taps[1]["down"][0] <= 0.46, f"after the pinch the tap landed at x {taps[1]['down'][0]}, expected between 0.29 and 0.46 in a zoomed view")
check(names[4], not scrolls(events), "two fingers in direct mode must not scroll")
check(names[4], len(pointers(events)) == 4, f"two fingers on the view moved the Mac's pointer: {len(pointers(events))} pointer events, expected the two clicks only")

events = segments[5]
taps = presses(events)
free = [entry for entry in pointers(events) if entry[2] == 0]
check(names[5], len(taps) == 2 and all(tap["button"] == 1 for tap in taps), f"expected a tap and a held drag, got {len(taps)} presses")
if free:
    # The pointer starts where the session before left it. The finger moves it to the right along its row.
    check(names[5], max(entry[0] for entry in free) - free[0][0] > 0.2, f"the pointer moved from {free[0][0]} to at most {max(entry[0] for entry in free)}")
    check(names[5], all(entry[1] == free[0][1] for entry in pointers(events)), "the pointer left its row")
if len(taps) == 2:
    check(names[5], len(taps[0]["path"]) == 1 and taps[0]["up"] == taps[0]["down"], "the tap moved the pointer")
    check(names[5], len(taps[1]["path"]) > 3 and taps[1]["up"] is not None and taps[1]["down"][0] - taps[1]["up"][0] > 0.05, f"the held drag did not move left: {taps[1]['down']} to {taps[1]['up']}")
check(names[5], not scrolls(events), "one finger on the trackpad must not scroll")

expected = ['text "a"', 'text "b"', "key 0x29 down", "key 0x29 up", "key 0xE3 down", "key 0x06 down", "key 0x06 up", "key 0xE3 up", "key 0x2A down", "key 0x2A up"]
check(names[6], keys(segments[6]) == expected, f"got {keys(segments[6])}")

expected = ["key 0x04 down", "key 0x04 up", "key 0xE3 down", "key 0x06 down", "key 0x06 up", "key 0xE3 up", "key 0xE1 down", "key 0x50 down", "key 0x50 up", "key 0xE1 up"]
check(names[7], keys(segments[7]) == expected, f"got {keys(segments[7])}")

for failure in failures:
    print(failure)
sys.exit(1 if failures else 0)
