"""Server discovery in the bot's probe: LINKS, slot choice and the shared list."""

import importlib.util
import json
import os
import socket
import ssl
import subprocess
import sys
import threading
import time

import pytest

PROBE_PATH = os.path.join(
    os.path.dirname(__file__), "..", "..", "compute", "files", "eggdrop-probe.py"
)
spec = importlib.util.spec_from_file_location("eggdrop_probe", PROBE_PATH)
eggdrop_probe = importlib.util.module_from_spec(spec)
spec.loader.exec_module(eggdrop_probe)

NOW = 1_800_000_000
SEEDS = ["irc.example.net:+6697", "irc.example.net:+9999"]
UPLINKS = {
    "se.hub": "swepipe.example",
    "underworld.example": "se.hub",
    "tngnet.example": "se.hub",
    "choopa.hub": "se.hub",
    "choopa.example": "choopa.hub",
    "mzima.example": "choopa.hub",
}
SECONDS = {
    "choopa.example": 0.5,
    "swepipe.example": 0.7,
    "underworld.example": 1.2,
    "tngnet.example": 1.3,
    "mzima.example": 10.9,
}


def found(seconds=SECONDS):
    return {
        name: {"entry": f"{name}:+6697", "seconds": took}
        for name, took in seconds.items()
    }


def tree():
    return eggdrop_probe.Topology(UPLINKS)


def test_two_slots_land_on_opposite_sides_of_the_hub_link():
    first, second = eggdrop_probe.pick_slots(found(), tree(), 2)
    assert first == "choopa.example"
    assert second == "swepipe.example"


def test_distance_counts_hops_through_hubs():
    assert tree().distance("choopa.example", "mzima.example") == 2
    assert tree().distance("choopa.example", "underworld.example") == 3


def test_without_links_distance_is_whether_the_seed_hosts_differ():
    flat = eggdrop_probe.Seeds(
        {"a.example": "us.example", "b.example": "us.example", "c.example": "eu"}
    )
    assert flat.distance("a.example", "b.example") == 0
    assert flat.distance("a.example", "c.example") == 1
    seconds = {"a.example": 0.1, "b.example": 0.2, "c.example": 2.0}
    assert eggdrop_probe.pick_slots(found(seconds), flat, 2) == [
        "a.example",
        "c.example",
    ]


def test_more_slots_than_servers_wrap():
    one = found({"choopa.example": 0.5})
    assert eggdrop_probe.pick_slots(one, tree(), 3) == ["choopa.example"] * 3


def test_failover_stays_on_the_slots_side():
    body = eggdrop_probe.server_list(
        ["choopa.example", "swepipe.example"], found(), tree(), SEEDS, NOW
    )
    assert body["slots"][0] == [
        "choopa.example:+6697",
        "mzima.example:+6697",
        "swepipe.example:+6697",
        "tngnet.example:+6697",
        "underworld.example:+6697",
        *SEEDS,
    ]
    assert body["slots"][1][0] == "swepipe.example:+6697"
    assert set(body["slots"][1][1:3]) == {
        "underworld.example:+6697",
        "tngnet.example:+6697",
    }
    assert body["spare"][0] == "choopa.example:+6697"
    assert body["spare"][-2:] == SEEDS


def test_a_seed_that_is_also_a_server_is_listed_once():
    body = eggdrop_probe.server_list(
        ["choopa.example"], found(), tree(), ["choopa.example:+6697"], NOW
    )
    assert body["slots"][0].count("choopa.example:+6697") == 1


def previous(slot_names, at=NOW - 86400):
    return {
        "at": at,
        "slots": [[f"{name}:+6697"] for name in slot_names],
        "spare": [],
    }


def test_an_equally_wide_previous_choice_is_kept():
    kept = eggdrop_probe.choose_slots(
        previous(["mzima.example", "underworld.example"]), found(), tree(), 2, NOW
    )
    assert kept == ["mzima.example", "underworld.example"]


def test_a_narrower_previous_choice_is_replaced():
    chosen = eggdrop_probe.choose_slots(
        previous(["swepipe.example", "underworld.example"]), found(), tree(), 2, NOW
    )
    assert chosen == ["choopa.example", "swepipe.example"]


def test_only_the_slot_whose_server_died_is_replaced():
    seconds = {k: v for k, v in SECONDS.items() if k != "underworld.example"}
    chosen = eggdrop_probe.choose_slots(
        previous(["mzima.example", "underworld.example"]),
        found(seconds),
        tree(),
        2,
        NOW,
    )
    assert chosen == ["mzima.example", "swepipe.example"]


def test_a_split_defers_the_choice_when_the_far_server_is_also_down():
    seconds = {k: v for k, v in SECONDS.items() if k != "choopa.example"}
    previous_list = previous(["choopa.example", "swepipe.example"])
    assert (
        eggdrop_probe.choose_slots(previous_list, found(seconds), split_tree(), 2, NOW)
        is None
    )


def test_failover_order_does_not_depend_on_latency():
    jittered = {name: 20 - took for name, took in SECONDS.items()}
    picks = ["choopa.example", "swepipe.example"]
    before = eggdrop_probe.server_list(picks, found(), tree(), SEEDS, NOW)
    after = eggdrop_probe.server_list(picks, found(jittered), tree(), SEEDS, NOW)
    assert before["slots"] == after["slots"]


def test_a_changed_slot_count_is_chosen_afresh():
    chosen = eggdrop_probe.choose_slots(
        previous(["mzima.example"]), found(), tree(), 2, NOW
    )
    assert chosen == ["choopa.example", "swepipe.example"]


def split_tree():
    nordic = {
        k: v for k, v in UPLINKS.items() if "choopa" not in k and "mzima" not in k
    }
    return eggdrop_probe.Topology(nordic)


def test_a_split_defers_the_choice():
    assert (
        eggdrop_probe.choose_slots(
            previous(["choopa.example", "swepipe.example"]),
            found(),
            split_tree(),
            2,
            NOW,
        )
        is None
    )


def test_a_split_that_outlasts_two_days_is_accepted():
    chosen = eggdrop_probe.choose_slots(
        previous(["choopa.example", "swepipe.example"], at=NOW - 3 * 86400),
        found(),
        split_tree(),
        2,
        NOW,
    )
    assert "choopa.example" not in chosen


def test_servers_outside_a_known_tree_are_not_chosen():
    extra = found({**SECONDS, "elsewhere.example": 0.1})
    assert "elsewhere.example" not in eggdrop_probe.pick_slots(extra, tree(), 2)


@pytest.fixture(scope="module")
def certificate(tmp_path_factory):
    directory = tmp_path_factory.mktemp("tls")
    key, cert = directory / "key.pem", directory / "cert.pem"
    subprocess.run(
        ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key]
        + ["-out", cert, "-subj", "/CN=localhost", "-days", "1"],
        check=True,
        capture_output=True,
    )
    return cert, key


def serve_once(certificate, links_reply):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(*certificate)
    listener = socket.socket(socket.AF_INET6)
    listener.bind(("::1", 0))
    listener.listen(1)

    def read_until(tls, word):
        buffer = b""
        while word not in buffer:
            data = tls.recv(4096)
            if not data:
                raise OSError("closed")
            buffer += data

    def serve():
        connection, _ = listener.accept()
        try:
            with context.wrap_socket(connection, server_side=True) as tls:
                tls.settimeout(5)
                read_until(tls, b"USER")
                tls.sendall(b":Irc.Test.Example 001 p :Welcome\r\n")
                read_until(tls, b"LINKS")
                tls.sendall(links_reply.encode())
                read_until(tls, b"QUIT")
        except OSError:
            pass
        finally:
            listener.close()

    threading.Thread(target=serve, daemon=True).start()
    return listener.getsockname()[1]


def test_a_visit_reports_the_server_name_and_the_tree(certificate):
    port = serve_once(
        certificate,
        ":s 364 p Irc.Test.Example irc.test.example :0 self\r\n"
        "PING :mid\r\n"
        ":s 364 p se.hub irc.test.example :1 hub\r\n"
        ":s 364 p irc.Prison.NET se.hub :2 leaf\r\n"
        ":s 364 p bad{name} se.hub :2 not a hostname\r\n"
        ":s 365 p * :End of /LINKS list.\r\n",
    )
    visit = eggdrop_probe.visit_address("localhost", "::1", port, want_links=True)
    assert visit.result["ok"] is True
    assert visit.name == "irc.test.example"
    assert visit.uplinks == {
        "se.hub": "irc.test.example",
        "irc.prison.net": "se.hub",
    }


@pytest.mark.parametrize(
    "reply",
    [
        ":s 365 p * :End of /LINKS list.\r\n",
        ":s 263 p LINKS :Server load is temporarily too heavy\r\n",
        ":s 481 p :Permission Denied\r\n",
    ],
)
def test_a_network_that_hides_links_gives_no_tree(certificate, reply):
    port = serve_once(certificate, reply)
    visit = eggdrop_probe.visit_address("localhost", "::1", port, want_links=True)
    assert visit.result["ok"] is True
    assert visit.uplinks == {}


LINKED = {"se.hub": "a.example", "b.example": "se.hub"}


def fake_network(monkeypatch, addresses, names, links=LINKED):
    """addresses: seed address -> name it welcomes as. names: name -> address."""

    def resolve(host, port):
        if host == "irc.example.net":
            return list(addresses)
        if host in names:
            return [names[host]]
        raise eggdrop_probe.Failure("no AAAA")

    visited = []

    def visit_address(host, address, port, want_links=False):
        visited.append((address, port))
        name = addresses.get(address)
        if name is None:
            return eggdrop_probe.Visit({"ok": False, "error": "timeout"}, "", {})
        uplinks = links if want_links else {}
        return eggdrop_probe.Visit({"ok": True, "seconds": 1.0}, name, uplinks)

    monkeypatch.setattr(eggdrop_probe, "resolve", resolve)
    monkeypatch.setattr(eggdrop_probe, "visit_address", visit_address)
    return visited


def test_discovery_adds_links_names_to_the_seed_names(monkeypatch):
    fake_network(
        monkeypatch,
        {"::a": "a.example", "::b": "b.example"},
        {"a.example": "::a", "b.example": "::b"},
    )
    results, servers, uplinks, origins = eggdrop_probe.discover(SEEDS, want_links=True)
    assert servers == {
        "a.example": {"entry": "a.example:+6697", "seconds": 1.0},
        "b.example": {"entry": "b.example:+6697", "seconds": 1.0},
    }
    assert results["a.example:+6697"]["ok"] is True
    assert results["se.hub:+6697"] == {"ok": False, "error": "no AAAA"}
    assert results[SEEDS[0]]["ok"] is True
    assert uplinks["b.example"] == "se.hub"
    assert origins == {"a.example": "irc.example.net", "b.example": "irc.example.net"}


def test_an_address_is_visited_once_per_port(monkeypatch):
    visited = fake_network(
        monkeypatch,
        {"::a": "a.example", "::b": "b.example"},
        {"a.example": "::a", "b.example": "::b"},
    )
    eggdrop_probe.discover(SEEDS, want_links=True)
    assert len(visited) == len(set(visited))


@pytest.fixture
def bucket(tmp_path, monkeypatch):
    """An aws command whose bucket is a directory; `fail` makes uploads fail."""
    directory = tmp_path / "bin"
    directory.mkdir()
    script = directory / "aws"
    script.write_text(
        f"#!{sys.executable}\n"
        "import os, shutil, sys\n"
        f"store = {str(tmp_path / 'stored.json')!r}\n"
        "source, target = sys.argv[3], sys.argv[4]\n"
        "if source.startswith('s3://'):\n"
        "    if not os.path.exists(store):\n"
        "        sys.exit('An error occurred (404) when calling the HeadObject operation')\n"
        "    sys.stdout.write(open(store).read())\n"
        f"elif os.path.exists({str(tmp_path / 'fail')!r}):\n"
        "    sys.exit('upload failed: AccessDenied')\n"
        "else:\n"
        "    shutil.copyfile(source, store)\n"
    )
    script.chmod(0o755)
    monkeypatch.setenv("PATH", f"{directory}{os.pathsep}{os.environ['PATH']}")
    monkeypatch.setenv("EGGDROP_BUCKET", "bots-bucket")
    fake_network(
        monkeypatch,
        {"::a": "a.example", "::b": "b.example"},
        {"a.example": "::a", "b.example": "::b"},
    )
    return tmp_path


def run_probe(directory, monkeypatch, spread="auto", slots=2, seeds=SEEDS):
    out, servers = directory / "probes.json", directory / "servers.json"
    argv = ["probe", str(out), str(servers), str(slots), spread, *seeds]
    monkeypatch.setattr(sys, "argv", argv)
    eggdrop_probe.main()
    return json.loads(out.read_text()), servers


def test_a_probe_writes_the_list_and_uploads_it(bucket, monkeypatch):
    body, servers = run_probe(bucket, monkeypatch)
    assert "error" not in body
    written = json.loads(servers.read_text())
    assert written == json.loads((bucket / "stored.json").read_text())
    assert [slot[0] for slot in written["slots"]] == [
        "a.example:+6697",
        "b.example:+6697",
    ]


def test_a_failed_upload_is_reported_and_leaves_no_local_list(bucket, monkeypatch):
    (bucket / "fail").touch()
    body, servers = run_probe(bucket, monkeypatch)
    assert body["error"] == "upload: upload failed: AccessDenied"
    assert body["results"]["a.example:+6697"]["ok"] is True
    assert not servers.exists()


def test_no_welcoming_server_writes_no_list(bucket, monkeypatch):
    fake_network(monkeypatch, {"::a": None}, {})
    body, servers = run_probe(bucket, monkeypatch)
    assert body["error"] == "no server welcomed"
    assert not servers.exists()
    assert not (bucket / "stored.json").exists()


def without_links(monkeypatch):
    fake_network(
        monkeypatch,
        {"::a": "a.example", "::b": "b.example"},
        {"a.example": "::a", "b.example": "::b"},
        links={},
    )


def store(directory, age, **fields):
    body = {
        **previous(["b.example", "a.example"], at=int(time.time()) - age),
        "spare": SEEDS,
        **fields,
    }
    (directory / "stored.json").write_text(json.dumps(body))
    return body


@pytest.mark.parametrize(
    "spread, links, expected",
    [("auto", LINKED, "topology"), ("auto", {}, "seeds"), ("seeds", LINKED, "seeds")],
)
def test_a_published_list_names_its_strategy(
    bucket, monkeypatch, spread, links, expected
):
    fake_network(
        monkeypatch,
        {"::a": "a.example", "::b": "b.example"},
        {"a.example": "::a", "b.example": "::b"},
        links=links,
    )
    body, servers = run_probe(bucket, monkeypatch, spread)
    assert "error" not in body
    assert json.loads(servers.read_text())["spread"] == expected


def test_a_failed_links_leaves_a_topology_list_in_place(bucket, monkeypatch):
    stored = store(bucket, age=86400, spread="topology")
    without_links(monkeypatch)
    body, servers = run_probe(bucket, monkeypatch)
    assert body["error"] == "LINKS gave no tree"
    assert json.loads((bucket / "stored.json").read_text()) == stored
    assert not servers.exists()


def test_links_failing_past_the_grace_falls_back_to_seeds(bucket, monkeypatch):
    store(bucket, age=3 * 86400, spread="topology")
    without_links(monkeypatch)
    body, servers = run_probe(bucket, monkeypatch)
    assert "error" not in body
    assert json.loads(servers.read_text())["spread"] == "seeds"


@pytest.mark.parametrize(
    "fields",
    [{"spare": ["irc.other.example:+6697"]}, {"slots": [["a.example:+6697"]]}],
    ids=["other-seeds", "other-slot-count"],
)
def test_links_grace_does_not_hold_a_list_for_another_configuration(
    bucket, monkeypatch, fields
):
    store(bucket, age=86400, spread="topology", **fields)
    without_links(monkeypatch)
    body, servers = run_probe(bucket, monkeypatch)
    assert "error" not in body
    assert json.loads(servers.read_text())["spread"] == "seeds"


def test_an_unnamed_list_with_uplinks_is_topology(bucket, monkeypatch):
    stored = store(bucket, age=86400, servers={"a.example:+6697": {"uplink": "se.hub"}})
    without_links(monkeypatch)
    body, _ = run_probe(bucket, monkeypatch)
    assert body["error"] == "LINKS gave no tree"
    assert json.loads((bucket / "stored.json").read_text()) == stored


def test_explicit_topology_never_falls_back(bucket, monkeypatch):
    without_links(monkeypatch)
    body, servers = run_probe(bucket, monkeypatch, "topology")
    assert body["error"] == "LINKS gave no tree"
    assert not servers.exists()
    assert not (bucket / "stored.json").exists()


def test_explicit_seeds_ignores_links(bucket, monkeypatch):
    fake_network(
        monkeypatch,
        {"::a": "a.example"},
        {"a.example": "::a", "b.example": "::b"},
    )
    _, servers = run_probe(bucket, monkeypatch, "seeds")
    assert set(json.loads(servers.read_text())["servers"]) == {"a.example:+6697"}


def test_explicit_seeds_spreads_over_the_seed_hosts():
    origins = {"a.example": "us", "b.example": "us", "c.example": "eu"}
    strategy = eggdrop_probe.spread_strategy("seeds", {}, origins, hold=False)
    seconds = {"a.example": 0.1, "b.example": 0.2, "c.example": 2.0}
    assert eggdrop_probe.pick_slots(found(seconds), strategy, 2) == [
        "a.example",
        "c.example",
    ]


def test_a_list_from_another_strategy_is_not_kept():
    listed_before = {
        **previous(["irc.one.example", "irc.two.example"]),
        "spread": "static",
    }
    assert eggdrop_probe.choose_slots(listed_before, found(), tree(), 2, NOW) == [
        "choopa.example",
        "swepipe.example",
    ]


@pytest.mark.parametrize("welcomes", [True, False])
def test_static_lists_the_seeds_in_order_for_each_slot(bucket, monkeypatch, welcomes):
    visited = []

    def probe(host, port):
        visited.append(f"{host}:+{port}")
        return {"ok": True, "seconds": 1.0} if welcomes else {"ok": False, "error": "x"}

    def discover(*_):
        raise AssertionError("static does not discover")

    monkeypatch.setattr(eggdrop_probe, "probe", probe)
    monkeypatch.setattr(eggdrop_probe, "discover", discover)
    seeds = ["one.example:+6697", "two.example:+7000"]
    body, servers = run_probe(bucket, monkeypatch, "static", slots=3, seeds=seeds)
    assert "error" not in body
    assert visited == seeds
    assert set(body["results"]) == set(seeds)
    written = json.loads(servers.read_text())
    assert written["spread"] == "static"
    assert written["slots"] == [seeds, seeds[::-1], seeds]
    assert written["spare"] == seeds
    assert written == json.loads((bucket / "stored.json").read_text())


def printed(tmp_path, content, slot, capsys, monkeypatch):
    path = tmp_path / "servers.json"
    if content is not None:
        path.write_text(content if isinstance(content, str) else json.dumps(content))
    monkeypatch.setattr(sys, "argv", ["probe", "servers", str(path), str(slot)])
    eggdrop_probe.main()
    return capsys.readouterr().out


def listed(at=None):
    return {
        "at": int(time.time()) if at is None else at,
        "slots": [["a.example:+6697", "b.example:+9999"], ["b.example:+9999"]],
        "spare": ["c.example:+7000"],
    }


@pytest.mark.parametrize(
    "slot, expected",
    [
        (0, "a.example +6697 b.example +9999\n"),
        (1, "b.example +9999\n"),
        (2, "a.example +6697 b.example +9999\n"),
        (-1, "c.example +7000\n"),
    ],
)
def test_servers_prints_the_slots_list(tmp_path, capsys, monkeypatch, slot, expected):
    assert printed(tmp_path, listed(), slot, capsys, monkeypatch) == expected


@pytest.mark.parametrize(
    "content",
    [
        None,
        "",
        "not json",
        [],
        {"at": "soon"},
        {**listed(), "slots": []},
        {**listed(), "slots": [["a.example:+6697; exec reboot"]]},
        {**listed(), "slots": [["[exec reboot]:+6697"]]},
        listed(at=1),
    ],
)
def test_servers_prints_nothing_for_an_unusable_file(
    tmp_path, capsys, monkeypatch, content
):
    assert printed(tmp_path, content, 0, capsys, monkeypatch) == ""
