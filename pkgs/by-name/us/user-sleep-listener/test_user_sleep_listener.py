"""Unit tests, with fakes in place of the D-Bus proxies of logind and systemd.

They mirror the scenarios of vm-test.nix, which runs the real ones.
"""

import asyncio
import os
from collections.abc import AsyncIterator, Callable
from typing import Any, Self

import pytest

import user_sleep_listener
from user_sleep_listener import LOGIND, Inhibitor, Logind, Systemd, follow_sleep


class FakeLogind:
    """Implements LogindManager. Inhibitors are pipes, as in the real one."""

    def __init__(self, asleep: bool = False) -> None:
        self.asleep = asleep
        self.pipes: list[int] = []  # Our end of each inhibitor ever given.
        self.send: Callable[[bool], None] = lambda _: None

    def on_prepare_for_sleep(self, callback: Callable[[bool], None]) -> None:
        self.send = callback

    async def get_preparing_for_sleep(self) -> bool:
        return self.asleep

    async def call_inhibit(self, what: str, who: str, why: str, mode: str) -> int:
        assert (what, mode) == ("sleep", "delay")
        if self.asleep:
            raise RuntimeError("OperationInProgress")
        ours, theirs = os.pipe()
        os.set_blocking(ours, False)
        self.pipes.append(ours)
        return theirs

    def announce(self, asleep: bool) -> None:
        self.asleep = asleep
        self.send(asleep)

    def held(self) -> list[bool]:
        """Tell which of the inhibitors given so far are still held."""
        return [self._is_open(pipe) for pipe in self.pipes]

    @staticmethod
    def _is_open(pipe: int) -> bool:
        try:
            return os.read(pipe, 1) != b""  # Nothing to read: closed.
        except BlockingIOError:
            return True


class FakeSystemd:
    """Implements SystemdManager, for two targets that conflict."""

    def __init__(self) -> None:
        self.requests: list[str] = []
        self.pending: dict[str, str] = {}  # Unit -> job
        self.hang = False  # Leave the jobs of sleep.target pending.
        self.subscribed = False
        self.notify: Callable[[int, str, str, str], None] = lambda *_: None

    def on_job_removed(self, callback: Callable[[int, str, str, str], None]) -> None:
        self.notify = callback

    async def call_subscribe(self) -> None:
        self.subscribed = True

    async def call_start_unit(self, name: str, mode: str) -> str:
        assert mode == "replace"
        self.requests.append(name)
        other = {"sleep.target": "awake.target", "awake.target": "sleep.target"}[name]
        if other in self.pending:
            self.finish(other, "canceled")
        job = f"/job/{len(self.requests)}"
        self.pending[name] = job
        if not (self.hang and name == "sleep.target"):
            # Before we return the job: the listener must cope with that order.
            self.finish(name, "done")
        return job

    def finish(self, unit: str, result: str) -> None:
        assert self.subscribed
        self.notify(0, self.pending.pop(unit), unit, result)


async def settle() -> None:
    """Let the listener handle everything that it has received."""
    for _ in range(20):
        await asyncio.sleep(0)


class Listener:
    """follow_sleep(), running against the fakes."""

    def __init__(self, asleep: bool = False) -> None:
        self.logind = FakeLogind(asleep)
        self.systemd = FakeSystemd()
        self.task: asyncio.Task[None] | None = None

    async def run(self) -> None:
        systemd = Systemd(self.systemd)
        self.systemd.on_job_removed(systemd._on_job_removed)
        await self.systemd.call_subscribe()
        self.task = asyncio.create_task(follow_sleep(Logind(self.logind), systemd))
        await settle()

    async def announce(self, asleep: bool) -> None:
        self.logind.announce(asleep)
        await settle()
        assert self.task is not None and not self.task.done()


@pytest.fixture
async def listeners() -> AsyncIterator[Callable[..., Any]]:
    started: list[Listener] = []

    async def start(**options: Any) -> Listener:
        listener = Listener(**options)
        started.append(listener)
        await listener.run()
        return listener

    yield start
    for listener in started:
        assert listener.task is not None
        listener.task.cancel()
        for pipe in listener.logind.pipes:
            os.close(pipe)


async def test_two_consecutive_suspends(listeners: Callable[..., Any]) -> None:
    listener = await listeners()
    assert listener.systemd.requests == ["awake.target"]
    assert listener.logind.held() == [True]

    await listener.announce(True)
    assert listener.systemd.requests[1:] == ["sleep.target"]
    assert listener.logind.held() == [False]

    await listener.announce(False)
    assert listener.systemd.requests[2:] == ["awake.target"]
    assert listener.logind.held() == [False, True]

    await listener.announce(True)
    assert listener.systemd.requests[3:] == ["sleep.target"]
    assert listener.logind.held() == [False, False]


async def test_sleep_waits_for_the_target(listeners: Callable[..., Any]) -> None:
    listener = await listeners()
    listener.systemd.hang = True
    await listener.announce(True)
    assert listener.logind.held() == [True]

    listener.systemd.finish("sleep.target", "done")
    await settle()
    assert listener.logind.held() == [False]


async def test_stuck_unit(listeners: Callable[..., Any]) -> None:
    """logind gives up on us and sleeps, and we must notice the resume."""
    listener = await listeners()
    listener.systemd.hang = True
    await listener.announce(True)
    await listener.announce(False)
    assert listener.systemd.requests == ["awake.target", "sleep.target", "awake.target"]
    assert listener.systemd.pending == {}
    # The late outcome must release the old inhibitor, and not the new one.
    assert listener.logind.held() == [False, True]

    listener.systemd.hang = False
    await listener.announce(True)
    assert listener.logind.held() == [False, False]


async def test_started_while_going_to_sleep(listeners: Callable[..., Any]) -> None:
    listener = await listeners(asleep=True)
    assert listener.systemd.requests == ["sleep.target"]
    assert listener.logind.held() == []

    await listener.announce(False)
    assert listener.systemd.requests[1:] == ["awake.target"]
    assert listener.logind.held() == [True]


@pytest.mark.parametrize("asleep", [False, True])
async def test_initial_state_repeated_by_a_signal(
        listeners: Callable[..., Any], asleep: bool) -> None:
    listener = await listeners(asleep=asleep)
    await listener.announce(asleep)
    assert listener.logind.held() == ([] if asleep else [True])

    await listener.announce(False)
    await listener.announce(True)
    assert listener.logind.held() == [False]


async def test_requests_are_sent_in_order(listeners: Callable[..., Any]) -> None:
    listener = await listeners()
    for asleep in (True, False, True, False):  # Without giving it time to react.
        listener.logind.send(asleep)
    await settle()
    assert listener.systemd.requests == [
        "awake.target", "sleep.target", "awake.target", "sleep.target", "awake.target"]
    assert listener.logind.held() == [False, False, True]


async def test_inhibitor_methods_can_be_repeated() -> None:
    logind = FakeLogind()
    inhibitor = Inhibitor(Logind(logind))
    outcome: asyncio.Future[str] = asyncio.get_running_loop().create_future()
    outcome.set_result("done")
    inhibitor.release_after(outcome)
    await inhibitor.take()
    await inhibitor.take()
    assert logind.held() == [True]
    inhibitor.release_after(outcome)
    inhibitor.release_after(outcome)
    await settle()
    assert logind.held() == [False]


class FakeBus:
    def __init__(self) -> None:
        self.closed = asyncio.Event()

    async def connect(self) -> Self:
        return self

    def disconnect(self) -> None:
        self.closed.set()

    async def wait_for_disconnect(self) -> None:
        await self.closed.wait()


class FakeDBusDaemon:
    def on_name_owner_changed(self, callback: Callable[[str, str, str], None]) -> None:
        self.change_owner = callback


class Main:
    """main(), running against the fakes."""

    def __init__(self, monkeypatch: pytest.MonkeyPatch) -> None:
        self.logind = FakeLogind()
        self.systemd = FakeSystemd()
        self.daemon = FakeDBusDaemon()
        self.buses: list[FakeBus] = []
        interfaces = {
            "org.freedesktop.login1.Manager": self.logind,
            "org.freedesktop.systemd1.Manager": self.systemd,
            "org.freedesktop.DBus": self.daemon,
        }

        def new_bus(**_options: Any) -> FakeBus:
            self.buses.append(FakeBus())
            return self.buses[-1]

        async def get_interface(_bus: Any, _name: str, _path: str, interface: str) -> Any:
            return interfaces[interface]

        monkeypatch.setattr(user_sleep_listener, "MessageBus", new_bus)
        monkeypatch.setattr(user_sleep_listener, "get_interface", get_interface)

    async def run(self) -> asyncio.Task[None]:
        async def exit_as_exception() -> None:
            try:  # asyncio lets SystemExit through, even out of a task.
                await user_sleep_listener.main()
            except SystemExit as error:
                raise RuntimeError(error.code) from error

        task = asyncio.create_task(exit_as_exception())
        await settle()
        assert self.systemd.requests == ["awake.target"]
        assert not task.done()
        return task


async def test_exits_when_logind_restarts(monkeypatch: pytest.MonkeyPatch) -> None:
    main = Main(monkeypatch)
    task = await main.run()
    main.daemon.change_owner("org.example.Other", ":1.1", "")
    await settle()
    assert not task.done()

    main.daemon.change_owner(LOGIND, ":1.2", "")
    with pytest.raises(RuntimeError, match="lost the connection"):
        await asyncio.wait_for(task, 1)


@pytest.mark.parametrize("bus", [0, 1])
async def test_exits_when_a_bus_is_lost(monkeypatch: pytest.MonkeyPatch, bus: int) -> None:
    main = Main(monkeypatch)
    task = await main.run()
    main.buses[bus].disconnect()
    with pytest.raises(RuntimeError, match="lost the connection"):
        await asyncio.wait_for(task, 1)


async def test_exits_on_errors(monkeypatch: pytest.MonkeyPatch) -> None:
    main = Main(monkeypatch)
    task = await main.run()
    main.logind.announce(True)
    await settle()
    main.logind.send(False)  # While logind still refuses inhibitors.
    with pytest.raises(RuntimeError, match="OperationInProgress"):
        await asyncio.wait_for(task, 1)
