#!/usr/bin/env python3
"""Mirror the system's sleep state into two systemd user targets.

    going to sleep:  start sleep.target (which stops awake.target)
    resumed:         start awake.target (which stops sleep.target)

The subtle part is making the machine wait for sleep.target.  For that we hold a
"delay inhibitor": a file descriptor that logind gives us, and that postpones
sleep until we close it, or until InhibitDelayMaxSec= (5s by default) expires.
It is used up by each sleep, so we take a new one on every resume.

Any failure is fatal: systemd restarts us and we start from logind's state.
"""

import asyncio
import os
import sys
from collections import defaultdict
from collections.abc import AsyncIterator, Callable
from typing import Any, Protocol, Self

from dbus_fast import BusType
from dbus_fast.aio import MessageBus

LOGIND = "org.freedesktop.login1"
SYSTEMD = "org.freedesktop.systemd1"


# dbus-fast creates the methods of its proxies at run time. These protocols
# describe the ones we use, for the type checker and for the tests.

class LogindManager(Protocol):
    def on_prepare_for_sleep(self, callback: Callable[[bool], None]) -> None: ...
    async def get_preparing_for_sleep(self) -> bool: ...
    async def call_inhibit(self, what: str, who: str, why: str, mode: str) -> int: ...


class SystemdManager(Protocol):
    def on_job_removed(self, callback: Callable[[int, str, str, str], None]) -> None: ...
    async def call_subscribe(self) -> None: ...
    async def call_start_unit(self, name: str, mode: str) -> str: ...


class Logind:
    """The parts of logind's D-Bus API that deal with sleep."""

    def __init__(self, manager: LogindManager) -> None:
        self._manager = manager

    @classmethod
    async def connect(cls, bus: MessageBus) -> Self:
        return cls(await get_interface(
            bus, LOGIND, "/org/freedesktop/login1", f"{LOGIND}.Manager"))

    async def sleep_states(self) -> AsyncIterator[bool]:
        """Yield the current state, then every change. True means asleep."""
        changes: asyncio.Queue[bool] = asyncio.Queue()
        # Subscribe before reading the state, so as not to miss a change.
        self._manager.on_prepare_for_sleep(changes.put_nowait)
        yield await self._manager.get_preparing_for_sleep()
        while True:
            yield await changes.get()

    async def delay_sleep(self) -> int:
        """Return a new delay inhibitor, as a file descriptor to close."""
        return await self._manager.call_inhibit(
            "sleep", "user-sleep-listener", "Reach the user sleep.target", "delay")


class Inhibitor:
    """Holds at most one delay inhibitor. Both methods can safely be repeated."""

    def __init__(self, logind: Logind) -> None:
        self._logind = logind
        self._fd: int | None = None

    async def take(self) -> None:
        """Make logind wait for us at the next sleep, if it does not already."""
        if self._fd is None:
            self._fd = await self._logind.delay_sleep()

    def release_after(self, outcome: asyncio.Future[str]) -> None:
        """Let the machine sleep once the outcome is known, whatever it is."""
        # Let go of the fd now: by the time the outcome is known, we may have
        # taken another one for the next sleep, which must not be closed.
        fd, self._fd = self._fd, None
        if fd is not None:
            outcome.add_done_callback(lambda _: os.close(fd))


class Systemd:
    """Starts units of the user's systemd."""

    def __init__(self, manager: SystemdManager) -> None:
        self._manager = manager
        # Outcome of each job, by D-Bus path. Created on demand, because we may
        # hear that a job is finished before we get to know its path.
        self._outcomes: defaultdict[str, asyncio.Future[str]] = defaultdict(
            asyncio.get_running_loop().create_future)

    @classmethod
    async def connect(cls, bus: MessageBus) -> Self:
        self = cls(await get_interface(
            bus, SYSTEMD, "/org/freedesktop/systemd1", f"{SYSTEMD}.Manager"))
        self._manager.on_job_removed(self._on_job_removed)
        await self._manager.call_subscribe()  # Or systemd sends no signals.
        return self

    def _on_job_removed(self, _id: int, job: str, unit: str, result: str) -> None:
        if unit in ("sleep.target", "awake.target"):
            print(f"{unit}: {result}", flush=True)
            self._outcomes[job].set_result(result)

    async def queue_start(self, target: str) -> asyncio.Future[str]:
        """Queue a job to start a target, and return a future for its outcome.

        Awaiting this method only waits for the job to be queued, so that a later
        one cannot overtake it. Await the future to wait for the job itself.
        Queuing a job cancels the pending ones that conflict with it.
        """
        return self._outcomes[await self._manager.call_start_unit(target, "replace")]


async def get_interface(
        bus: MessageBus, service: str, path: str, interface: str) -> Any:
    description = await bus.introspect(service, path)
    return bus.get_proxy_object(service, path, description).get_interface(interface)


async def follow_sleep(logind: Logind, systemd: Systemd) -> None:
    inhibitor = Inhibitor(logind)
    async for asleep in logind.sleep_states():
        if asleep:
            # Do not wait for the outcome here: if a unit hangs, logind sleeps
            # anyway after a while, and we must still notice the resume.
            outcome = await systemd.queue_start("sleep.target")
            inhibitor.release_after(outcome)
        else:
            await inhibitor.take()
            # Also cancels the start of sleep.target, if it is still pending.
            await systemd.queue_start("awake.target")


async def main() -> None:
    # Inhibitors are file descriptors, which D-Bus only passes on request.
    bus = await MessageBus(bus_type=BusType.SYSTEM, negotiate_unix_fd=True).connect()

    # If logind restarts, it forgets our inhibitor. Treat it as a lost connection.
    def on_owner_changed(name: str, _old: str, _new: str) -> None:
        if name == LOGIND:
            bus.disconnect()

    dbus = await get_interface(
        bus, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus")
    dbus.on_name_owner_changed(on_owner_changed)

    user_bus = await MessageBus(bus_type=BusType.SESSION).connect()

    follower: asyncio.Task[None] = asyncio.create_task(
        follow_sleep(await Logind.connect(bus), await Systemd.connect(user_bus)))
    disconnections = [
        asyncio.create_task(b.wait_for_disconnect())  # type: ignore[no-untyped-call]
        for b in (bus, user_bus)]
    await asyncio.wait(
        {follower, *disconnections}, return_when=asyncio.FIRST_COMPLETED)
    if follower.done():
        follower.result()  # Raises whatever stopped it.
    sys.exit("lost the connection to logind or systemd")


if __name__ == "__main__":
    asyncio.run(main())
