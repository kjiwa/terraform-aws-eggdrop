#!/usr/bin/env python3
"""Find the servers of one IRC network that welcome a client over IPv6 and TLS.

Usage: eggdrop-probe OUT_FILE SERVERS_FILE SLOTS SPREAD HOST:+PORT...
       eggdrop-probe servers SERVERS_FILE SLOT

The first form probes. SPREAD is auto, topology, seeds or static. With static
the servers are the seeds, in the order given. Otherwise they are the names the
seed hosts' addresses welcome as, plus, except with seeds, the names LINKS
lists. Each gets a TLS connection and a random nick, and no channel is joined. OUT_FILE holds {"at": <epoch>, "results":
{"HOST:+PORT": {"ok": true, "seconds": 1.3} | {"ok": false, "error": "no AAAA"}}},
with "error" beside or in place of the results when the probe could not finish;
the status page reads it through the bot's snapshot
(modules/status/plugin/plugin.py). The servers each nick slot connects to go to
the bot bucket as bots/servers.json and then to SERVERS_FILE.

The second form prints SLOT's servers as "host +port ...", or nothing when
SERVERS_FILE is unusable. SLOT -1 is a bot with no slot.
"""

import collections
import json
import os
import re
import secrets
import socket
import ssl
import subprocess
import sys
import time

WELCOME_SECONDS = 30
LINKS_SECONDS = 15
AWS_SECONDS = 30
ERROR_MAX_CHARS = 120
CANDIDATES_MAX = 50
# 465 banned, 464 bad password, 463 not permitted, 432 bad nick, 484 restricted.
REFUSALS = ("465", "464", "463", "432", "484")
NICK_IN_USE = "433"
# 365 ends the list; 263 and 481 are a server declining to give one.
LINKS_OVER = ("365", "263", "481")
SERVERS_KEY = "bots/servers.json"
SERVERS_MAX_AGE_SECONDS = 7 * 86400
# A split hides the far side from LINKS, so a choice made during one would put
# every slot on the same side. A server still missing after this has left.
SPLIT_GRACE_SECONDS = 2 * 86400
# Names come from the network and reach Tcl, so only hostnames are accepted.
NAME = re.compile(r"[a-z0-9]([a-z0-9.-]*[a-z0-9])?\Z")
ENTRY = re.compile(r"([A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?):\+([0-9]{1,5})\Z")

# name is what the server calls itself in its welcome; uplinks maps each server
# LINKS listed to the server it hangs off.
Visit = collections.namedtuple("Visit", "result name uplinks")


class Failure(Exception):
    pass


# Python before 3.10 raises socket.timeout, and an SSL socket's own timeout
# error, rather than TimeoutError, so a timeout is told by the deadline.
def timed_out(error, deadline):
    return isinstance(error, TimeoutError) or time.monotonic() >= deadline


def failure_text(stage, error, deadline):
    if timed_out(error, deadline):
        return "timeout"
    return f"{stage}: {error.strerror or error}"


def read_lines(connection, deadline):
    buffer = b""
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise Failure("timeout")
        connection.settimeout(remaining)
        try:
            data = connection.recv(4096)
        except OSError as error:
            raise Failure(failure_text("read", error, deadline)) from None
        if not data:
            raise Failure("closed")
        buffer += data
        *lines, buffer = buffer.split(b"\n")
        for line in lines:
            yield line.decode(errors="replace").strip()


def random_nick():
    return f"p{secrets.token_hex(4)}"


def refusal_text(numeric, line):
    return f"{numeric} {line.partition(' :')[2]}"[:ERROR_MAX_CHARS]


def await_welcome(connection, lines, deadline):
    """Returns the name the server welcomes as."""
    nick_retried = False
    for line in lines:
        words = line.split()
        numeric = words[1] if len(words) > 1 else ""
        if line.startswith("PING"):
            connection.sendall(f"PONG {line[5:]}\r\n".encode())
        elif line.startswith("ERROR") or numeric == "ERROR":
            raise Failure(line[:ERROR_MAX_CHARS])
        elif numeric in REFUSALS:
            raise Failure(refusal_text(numeric, line))
        elif numeric == NICK_IN_USE:
            if nick_retried:
                raise Failure(refusal_text(numeric, line))
            nick_retried = True
            connection.sendall(f"NICK {random_nick()}\r\n".encode())
        elif numeric == "001":
            return server_name(words[0].lstrip(":"))


def server_name(text):
    name = text.lower()
    return name if NAME.match(name) else ""


def collect_links(lines, connection):
    uplinks = {}
    for line in lines:
        words = line.split()
        numeric = words[1] if len(words) > 1 else ""
        if line.startswith("PING"):
            connection.sendall(f"PONG {line[5:]}\r\n".encode())
        elif numeric in LINKS_OVER:
            return uplinks
        elif numeric == "364" and len(words) > 4:
            name, uplink = server_name(words[3]), server_name(words[4])
            if name and uplink and name != uplink:
                uplinks[name] = uplink
    return {}


def read_links(connection):
    """The network's server tree, or {} when the server does not give one."""
    try:
        connection.sendall(b"LINKS\r\n")
        deadline = time.monotonic() + LINKS_SECONDS
        return collect_links(read_lines(connection, deadline), connection)
    except (Failure, OSError):
        return {}


def resolve(host, port):
    try:
        found = socket.getaddrinfo(host, port, socket.AF_INET6, socket.SOCK_STREAM)
    except socket.gaierror:
        raise Failure("no AAAA") from None
    return list(dict.fromkeys(info[4][0] for info in found))


def connect(host, address, port, deadline):
    raw = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
    try:
        raw.settimeout(max(deadline - time.monotonic(), 0.001))
        raw.connect((address, port))
    except OSError as error:
        raw.close()
        raise Failure(failure_text("connect", error, deadline)) from None
    # A bot does not verify the server's certificate either: the question is
    # whether the server welcomes, not whether it is who it says.
    context = ssl.create_default_context()
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.check_hostname = False
    context.verify_mode = ssl.CERT_NONE
    try:
        raw.settimeout(max(deadline - time.monotonic(), 0.001))
        return context.wrap_socket(raw, server_hostname=host)
    except OSError as error:
        raw.close()
        raise Failure("timeout" if timed_out(error, deadline) else "tls") from None


def quit_politely(connection):
    try:
        connection.sendall(b"QUIT\r\n")
    except OSError:
        pass


def failed(error):
    return Visit({"ok": False, "error": error}, "", {})


def visit_address(
    host, address, port, want_links=False, welcome_seconds=WELCOME_SECONDS
):
    started = time.monotonic()
    deadline = started + welcome_seconds
    try:
        connection = connect(host, address, port, deadline)
    except Failure as failure:
        return failed(str(failure))
    try:
        nick = random_nick()
        connection.sendall(f"NICK {nick}\r\nUSER {nick} 0 * :{nick}\r\n".encode())
        name = await_welcome(connection, read_lines(connection, deadline), deadline)
        elapsed = round(time.monotonic() - started, 1)
        uplinks = read_links(connection) if want_links else {}
        quit_politely(connection)
        return Visit({"ok": True, "seconds": elapsed}, name, uplinks)
    except Failure as failure:
        return failed(str(failure))
    except OSError as error:
        return failed(f"write: {error.strerror or error}")
    finally:
        connection.close()


def probe(host, port, welcome_seconds=WELCOME_SECONDS):
    try:
        address = resolve(host, port)[0]
    except Failure as failure:
        return {"ok": False, "error": str(failure)}
    return visit_address(host, address, port, welcome_seconds=welcome_seconds).result


def parse_server(entry):
    host, _, port = entry.rpartition(":")
    return host, int(port.lstrip("+"))


def write_body(path, fields, now=None):
    body = {"at": int(time.time() if now is None else now), **fields}
    temporary = f"{path}.tmp"
    with open(temporary, "w") as out:
        json.dump(body, out)
    os.replace(temporary, path)


def survey_seed(entry, visits, want_links):
    """Visits every address of a seed."""
    host, port = parse_server(entry)
    try:
        addresses = resolve(host, port)
    except Failure as failure:
        return [failed(str(failure))]
    for address in addresses:
        visits[address, port] = visit_address(
            host, address, port, want_links=want_links
        )
    return [visits[address, port] for address in addresses]


def seed_result(found):
    welcomed = [visit.result for visit in found if visit.result["ok"]]
    return welcomed[0] if welcomed else found[-1].result


def visit_name(name, port, visits):
    try:
        address = resolve(name, port)[0]
    except Failure as failure:
        return {"ok": False, "error": str(failure)}
    if (address, port) not in visits:
        visits[address, port] = visit_address(name, address, port)
    return visits[address, port].result


def probe_name(name, ports, visits, results):
    """The first port the named server welcomes on, as a server, or None."""
    for port in ports:
        entry = f"{name}:+{port}"
        result = visit_name(name, port, visits)
        results[entry] = result
        if result["ok"]:
            return {"entry": entry, "seconds": result["seconds"]}
    return None


class Topology:
    """How far apart two servers are: hops in the LINKS tree."""

    name = "topology"

    def __init__(self, uplinks):
        self.uplinks = uplinks
        self.neighbours = collections.defaultdict(set)
        for name, uplink in uplinks.items():
            self.neighbours[name].add(uplink)
            self.neighbours[uplink].add(name)

    def knows(self, name):
        return name in self.neighbours

    def uplink(self, name):
        return self.uplinks.get(name, "")

    def distance(self, a, b):
        hops = {a: 0}
        queue = collections.deque([a])
        while queue:
            name = queue.popleft()
            for neighbour in self.neighbours.get(name, ()):
                if neighbour not in hops:
                    hops[neighbour] = hops[name] + 1
                    queue.append(neighbour)
        return hops.get(b, 0)


class Seeds:
    """How far apart two servers are, on a network that hides LINKS: whether
    they were found through different seed hosts."""

    name = "seeds"

    def __init__(self, origins):
        self.origins = origins

    def knows(self, name):
        return True

    def uplink(self, name):
        return ""

    def distance(self, a, b):
        return int(self.origins.get(a) != self.origins.get(b))


def recorded_spread(previous):
    """The strategy that chose a published list, or None when it cannot be told.
    Only a list chosen over the tree has uplinks."""
    if "spread" in previous:
        return previous["spread"]
    servers = previous.get("servers")
    listed = servers.values() if isinstance(servers, dict) else ()
    linked = any(isinstance(s, dict) and s.get("uplink") for s in listed)
    return "topology" if linked else None


def tree_list_holds(previous, seeds, count, now):
    """Whether a LINKS that gave nothing should leave the published list alone."""
    return (
        recorded_spread(previous) == "topology"
        and now - previous.get("at", 0) < SPLIT_GRACE_SECONDS
        and len(slot_names(previous, count)) == count
        and set(seeds) <= set(previous.get("spare") or ())
    )


def spread_strategy(requested, uplinks, origins, hold):
    if requested == "seeds":
        return Seeds(origins)
    if uplinks:
        return Topology(uplinks)
    if requested == "topology" or hold:
        raise Failure("LINKS gave no tree")
    return Seeds(origins)


def discover(seeds, want_links):
    """Returns (probe results by entry, welcoming servers by name, the LINKS
    uplinks, the seed host each welcoming name was found through)."""
    visits, results, origins, uplinks = {}, {}, {}, {}
    for entry in seeds:
        found = survey_seed(entry, visits, want_links)
        results[entry] = seed_result(found)
        for visit in found:
            if visit.name:
                origins.setdefault(visit.name, parse_server(entry)[0].lower())
            # A server split from the network lists only its own side.
            if len(visit.uplinks) > len(uplinks):
                uplinks = visit.uplinks
    ports = list(dict.fromkeys(parse_server(entry)[1] for entry in seeds))
    names = list(dict.fromkeys([*origins, *uplinks, *uplinks.values()]))
    servers = {}
    for name in names[:CANDIDATES_MAX]:
        server = probe_name(name, ports, visits, results)
        if server:
            servers[name] = server
    return results, servers, uplinks, origins


def pick_slots(servers, strategy, count, keep=()):
    """One server per slot: the kept ones where they still qualify, and for the
    rest the fastest, then each the farthest from those already picked."""
    eligible = [name for name in servers if strategy.knows(name)] or list(servers)
    picks = [name if name in eligible else None for name in keep]
    picks += [None] * (count - len(picks))
    for slot in range(count):
        if picks[slot] or not eligible:
            continue
        taken = [name for name in picks if name]
        unused = [name for name in eligible if name not in taken]
        picks[slot] = min(
            unused or eligible,
            key=lambda name: (
                -min((strategy.distance(name, p) for p in taken), default=0),
                servers[name]["seconds"],
                name,
            ),
        )
    return [name for name in picks if name]


def width(picks, strategy):
    pairs = [(a, b) for i, a in enumerate(picks) for b in picks[i + 1 :]]
    return min((strategy.distance(a, b) for a, b in pairs), default=0)


def slot_names(previous, count):
    try:
        names = [parse_server(slot[0])[0] for slot in previous["slots"]]
    except (KeyError, IndexError, TypeError, ValueError, AttributeError):
        return []
    return names if len(names) == count else []


def choose_slots(previous, servers, strategy, count, now):
    """The servers for each slot, or None to leave the previous list in place.
    A slot keeps its server while that welcomes and the choice stays as wide as
    a fresh one, so latency jitter and one dead server do not move the others."""
    fresh = pick_slots(servers, strategy, count)
    kept = slot_names(previous, count)
    if not kept or recorded_spread(previous) not in (None, strategy.name):
        return fresh
    missing = not all(strategy.knows(name) for name in kept)
    if missing and now - previous.get("at", 0) < SPLIT_GRACE_SECONDS:
        return None
    repaired = pick_slots(servers, strategy, count, kept)
    return repaired if width(repaired, strategy) >= width(fresh, strategy) else fresh


def server_list(picks, servers, strategy, seeds, now):
    def entries(names):
        listed = [servers[name]["entry"] for name in names]
        return list(dict.fromkeys([*listed, *seeds]))

    def nearest_to(pick):
        return sorted(
            servers,
            key=lambda name: (
                name != pick,
                not strategy.knows(name),
                strategy.distance(pick, name),
                name,
            ),
        )

    fastest = sorted(servers, key=lambda name: (servers[name]["seconds"], name))
    return {
        "at": int(now),
        "spread": strategy.name,
        "slots": [entries(nearest_to(pick)) for pick in picks],
        "spare": entries(fastest),
        "servers": {
            server["entry"]: {
                "seconds": server["seconds"],
                "uplink": strategy.uplink(name),
            }
            for name, server in servers.items()
        },
    }


def static_list(slots, seeds, now):
    def starting_at(index):
        return [*seeds[index:], *seeds[:index]]

    return {
        "at": int(now),
        "spread": "static",
        "slots": [starting_at(slot % len(seeds)) for slot in range(slots)],
        "spare": list(seeds),
        "servers": {},
    }


def aws(*arguments):
    return subprocess.run(
        ["aws", "s3", "cp", *arguments, "--only-show-errors"],
        capture_output=True,
        check=False,
        text=True,
        timeout=AWS_SECONDS,
    )


def last_line(text):
    return (text.strip().splitlines() or ["no output"])[-1]


def shared_url():
    return f"s3://{os.environ['EGGDROP_BUCKET']}/{SERVERS_KEY}"


def read_shared_list():
    done = aws(shared_url(), "-")
    if done.returncode != 0:
        if "(404)" in done.stderr:
            return {}
        raise Failure(f"read: {last_line(done.stderr)}")
    try:
        body = json.loads(done.stdout)
    except ValueError:
        return {}
    return body if isinstance(body, dict) else {}


def publish(path, body):
    temporary = f"{path}.probe"
    with open(temporary, "w") as out:
        json.dump(body, out)
    try:
        done = aws(temporary, shared_url())
        if done.returncode != 0:
            raise Failure(f"upload: {last_line(done.stderr)}")
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.remove(temporary)


def update_server_list(path, slots, seeds, discovered, requested):
    servers, uplinks, origins = discovered
    if not servers:
        raise Failure("no server welcomed")
    now = time.time()
    previous = read_shared_list()
    hold = tree_list_holds(previous, seeds, slots, now)
    strategy = spread_strategy(requested, uplinks, origins, hold)
    picks = choose_slots(previous, servers, strategy, slots, now)
    if picks is not None:
        publish(path, server_list(picks, servers, strategy, seeds, now))


def survey(servers_path, slots, requested, seeds):
    """Returns (probe results by entry, the step that updates the server list)."""
    if requested == "static":
        results = {entry: probe(*parse_server(entry)) for entry in seeds}
        return results, lambda: publish(
            servers_path, static_list(slots, seeds, time.time())
        )
    results, *discovered = discover(seeds, want_links=requested != "seeds")
    return results, lambda: update_server_list(
        servers_path, slots, seeds, discovered, requested
    )


def run_probe(servers_path, slots, requested, seeds):
    """The fields of OUT_FILE: the results, and why the list was not updated."""
    results, update = survey(servers_path, slots, requested, seeds)
    try:
        update()
    except (Failure, OSError, subprocess.SubprocessError) as error:
        return {"results": results, "error": str(error)[:ERROR_MAX_CHARS]}
    return {"results": results}


def slot_entries(body, slot):
    if not 0 <= time.time() - body["at"] < SERVERS_MAX_AGE_SECONDS:
        return []
    if slot < 0:
        return body["spare"]
    return body["slots"][slot % len(body["slots"])]


def print_servers(path, slot):
    try:
        with open(path) as source:
            entries = slot_entries(json.load(source), slot)
        matches = [ENTRY.match(entry) for entry in entries]
    except (OSError, ValueError, KeyError, TypeError, ZeroDivisionError):
        return
    if matches and all(matches):
        print(" ".join(f"{m.group(1)} +{m.group(3)}" for m in matches))


def main():
    if sys.argv[1] == "servers":
        print_servers(sys.argv[2], int(sys.argv[3]))
        return
    path, servers_path, slots, requested, seeds = *sys.argv[1:5], sys.argv[5:]
    try:
        fields = run_probe(servers_path, int(slots), requested, seeds)
    except Exception as error:  # noqa: BLE001 - any death must reach the status page
        fields = {"error": f"{type(error).__name__}: {error}"[:ERROR_MAX_CHARS]}
    write_body(path, fields)


if __name__ == "__main__":
    main()
