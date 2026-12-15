"""Tests de la parte de KioskRoot que atiende al control remoto (ui/app.py).

``ui/app.py`` importa Kivy, que no está en la máquina de desarrollo ni debe abrir
una ventana en CI. Por eso se sustituyen los módulos ``kivy.*`` por stubs mínimos
antes de importar, y los métodos se prueban sobre una instancia creada con
``__new__`` (sin construir widgets) a la que se le inyectan fakes.

Ejecución:
    PYTHONPATH=. python -m unittest tests.test_remote_backend
"""
from __future__ import annotations

import os
import sys
import time
import types
import unittest
from types import SimpleNamespace

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..")))


class _Meta(type):
    def __getattr__(cls, name):
        if name.startswith("__"):
            raise AttributeError(name)
        return lambda *a, **k: _Dummy()

    def __mul__(cls, other):
        return 1


class _Dummy(metaclass=_Meta):
    def __init__(self, *a, **k):
        pass

    def __call__(self, *a, **k):
        return _Dummy()

    def __getattr__(self, name):
        if name.startswith("__"):
            raise AttributeError(name)
        return _Dummy()


class _KivyModule(types.ModuleType):
    def __getattr__(self, name):
        if name.startswith("__"):
            raise AttributeError(name)
        if name in ("dp", "sp"):
            return lambda x: x
        return _Meta(name, (_Dummy,), {})


_KIVY_MODULES = [
    "kivy", "kivy.app", "kivy.clock", "kivy.core", "kivy.core.window", "kivy.graphics",
    "kivy.metrics", "kivy.uix", "kivy.uix.behaviors", "kivy.uix.boxlayout",
    "kivy.uix.button", "kivy.uix.floatlayout", "kivy.uix.gridlayout", "kivy.uix.image",
    "kivy.uix.label", "kivy.uix.scrollview", "kivy.properties", "kivy.config",
    "kivy.core.text", "kivy.uix.widget", "kivy.lang", "kivy.uix.anchorlayout",
    "kivy.uix.relativelayout", "kivy.core.image", "kivy.animation", "kivy.utils",
    "kivy.uix.stencilview", "kivy.uix.screenmanager",
]


def _load_app():
    """Importa ui.app; usa Kivy real si está instalado y, si no, stubs."""
    try:
        import kivy  # noqa: F401
        real = True
    except ImportError:
        real = False
    if not real:
        for name in _KIVY_MODULES:
            sys.modules[name] = _KivyModule(name)
    else:  # con Kivy real hace falta evitar que abra una ventana
        os.environ.setdefault("KIVY_NO_ARGS", "1")
    import ui.app as app
    return app


app = _load_app()


def _stream(source, label=None, height=None):
    from scraper.plugin_client import Stream
    return Stream(
        url=f"http://x.test/{source}.m3u8", source=source, resolution_height=height,
        referer=None, origin=None, label=label or f"🏈 {source} | Canal {source}\n📺 Quality: HD",
    )


def _game(event_id, playable=True, state="in"):
    return SimpleNamespace(
        event_id=event_id, away_abbr="PIT", home_abbr="JAX", away_name="Pittsburgh",
        home_name="Jacksonville", title="Pittsburgh vs Jacksonville", state=state,
        start=None, status_text=lambda: "Q3", is_playable=lambda: playable,
        is_final=False,
    )


def _card(event_id, playable=True):
    card = SimpleNamespace(
        game=_game(event_id, playable), event_id=event_id, _busy=False, _switcher=None,
        status_text="Q3", statuses=[],
    )
    card.set_status = lambda text, color=None: card.statuses.append(text)
    card._status_color = lambda: None
    return card


class _Unavail:
    def __init__(self):
        self.marked = []

    def is_unavailable(self, event_id):
        return event_id in self.marked

    def mark(self, event_id):
        self.marked.append(event_id)


class RemoteBackendTests(unittest.TestCase):
    def setUp(self) -> None:
        root = app.KioskRoot.__new__(app.KioskRoot)
        self.card = _card("ev1")
        self.other = _card("ev2")
        self.calls: list = []
        root._cards = [self.card, self.other]
        root._remote_streams = {}
        root._overlay_visible = False
        root._overlay = SimpleNamespace(card=None)
        root._unavailable = _Unavail()
        root._signature = ("x",)
        root._from_plugin = True
        root.player = SimpleNamespace(stop=lambda: self.calls.append("player.stop"))
        root._begin_resolution = lambda card, autoplay: self.calls.append(("resolve", card.event_id, autoplay))
        root._on_select = lambda card: self.calls.append(("select", card.event_id))
        root._stop_playback_watch = lambda: self.calls.append("watch.stop")
        root._start_playback_watch = lambda card: self.calls.append("watch.start")
        root._acquire_playback_lock = lambda: self.calls.append("lock.acquire")
        root._release_playback_lock = lambda: self.calls.append("lock.release")
        root._hide_overlay = self._hide
        root._show_overlay = self._show
        self.played: list = []
        root._play_stream = lambda stream: self.played.append(stream.source)
        self.root = root

    def _show(self, card):
        self.root._overlay.card = card
        self.root._overlay_visible = True
        self.calls.append("overlay.show")

    def _hide(self):
        self.root._overlay_visible = False
        self.calls.append("overlay.hide")

    def _cache(self, event_id="ev1", n=3, age=0.0, state="ok"):
        from scraper.source_switcher import SourceSwitcher
        sw = SourceSwitcher([_stream(f"s{i}") for i in range(n)], max_height=1080) if n else None
        self.root._remote_streams[event_id] = {
            "switcher": sw, "at": time.monotonic() - age, "state": state,
        }
        return sw

    # -- remote_streams -- #
    def test_streams_unknown_match(self) -> None:
        code, body = self.root.remote_streams("nope")
        self.assertEqual((code, body["error"]), (404, "unknown_match"))

    def test_streams_starts_search_without_autoplay(self) -> None:
        code, body = self.root.remote_streams("ev1")
        self.assertEqual(code, 202)
        self.assertEqual(self.calls, [("resolve", "ev1", False)])

    def test_streams_returns_cached_list(self) -> None:
        self._cache()
        code, body = self.root.remote_streams("ev1")
        self.assertEqual(code, 200)
        self.assertEqual([s["source"] for s in body["streams"]], ["s0", "s1", "s2"])
        self.assertEqual(body["streams"][0]["name"], "Canal s0")
        self.assertIsNone(body["current"])
        self.assertEqual(self.calls, [])

    def test_streams_stale_or_refresh_searches_again(self) -> None:
        self._cache(age=app.KioskRoot._STREAMS_TTL + 1)
        self.assertEqual(self.root.remote_streams("ev1")[0], 202)
        self._cache()
        self.assertEqual(self.root.remote_streams("ev1", refresh=True)[0], 202)

    def test_streams_empty_result_is_reported(self) -> None:
        self._cache(n=0, state="empty")
        code, body = self.root.remote_streams("ev1")
        self.assertEqual((code, body["error"]), (409, "no_streams"))

    def test_streams_while_resolving_is_202_without_new_search(self) -> None:
        self.card._busy = True
        self.assertEqual(self.root.remote_streams("ev1")[0], 202)
        self.assertEqual(self.calls, [])

    def test_streams_blocked_when_other_match_is_active(self) -> None:
        self.root._overlay.card = self.other
        self.root._overlay_visible = True
        code, body = self.root.remote_streams("ev1")
        self.assertEqual((code, body["error"]), (409, "busy"))

    def test_streams_not_playable(self) -> None:
        self.card.game = _game("ev1", playable=False, state="pre")
        code, body = self.root.remote_streams("ev1")
        self.assertEqual((code, body["error"]), (409, "not_playable"))

    def test_streams_reports_current_while_playing(self) -> None:
        sw = self._cache()
        sw.select(1)
        self.card._switcher = sw
        self.root._overlay.card = self.card
        self.root._overlay_visible = True
        code, body = self.root.remote_streams("ev1")
        self.assertEqual((code, body["current"]), (200, 1))

    # -- remote_play con índice -- #
    def test_play_index_starts_that_stream(self) -> None:
        sw = self._cache()
        code, body = self.root.remote_play("ev1", 2)
        self.assertEqual((code, body["stream_index"]), (200, 2))
        self.assertEqual(self.played, ["s2"])
        self.assertEqual(sw.index(), (3, 3))
        self.assertIs(self.card._switcher, sw)
        self.assertEqual(
            self.calls,
            ["watch.stop", "player.stop", "lock.acquire", "overlay.show", "watch.start"],
        )

    def test_play_index_can_switch_while_playing(self) -> None:
        sw = self._cache()
        self.root.remote_play("ev1", 0)
        self.calls.clear()
        code, body = self.root.remote_play("ev1", 1)
        self.assertEqual(code, 200)
        self.assertEqual(self.played, ["s0", "s1"])
        self.assertEqual(self.calls[:2], ["watch.stop", "player.stop"])
        self.assertEqual(self.root.remote_status()["stream_index"], 1)

    def test_play_index_errors(self) -> None:
        code, body = self.root.remote_play("ev1", 0)
        self.assertEqual((code, body["error"]), (409, "no_streams"))
        self._cache()
        code, body = self.root.remote_play("ev1", 9)
        self.assertEqual((code, body["error"]), (404, "unknown_stream"))
        self.assertEqual(self.played, [])
        self.card._busy = True
        code, body = self.root.remote_play("ev1", 0)
        self.assertEqual((code, body["error"]), (409, "busy"))

    def test_play_index_other_match_playing(self) -> None:
        self._cache()
        self.root._overlay.card = self.other
        self.root._overlay_visible = True
        code, body = self.root.remote_play("ev1", 0)
        self.assertEqual((code, body["error"]), (409, "busy"))

    def test_play_index_stale_when_idle(self) -> None:
        self._cache(age=app.KioskRoot._STREAMS_TTL + 1)
        code, body = self.root.remote_play("ev1", 0)
        self.assertEqual((code, body["error"]), (409, "stale"))

    def test_play_index_failure_returns_502_and_goes_idle(self) -> None:
        self._cache()

        def boom(stream):
            raise RuntimeError("mpv no arrancó")

        self.root._play_stream = boom
        code, body = self.root.remote_play("ev1", 0)
        self.assertEqual((code, body["error"]), (502, "play_failed"))
        self.assertIn("lock.release", self.calls)
        self.assertIn("overlay.hide", self.calls)
        self.assertEqual(self.root.remote_status()["state"], "idle")

    # -- remote_play sin índice (comportamiento previo) -- #
    def test_play_without_index_still_autoplays(self) -> None:
        code, body = self.root.remote_play("ev1")
        self.assertEqual((code, body["state"]), (202, "resolving"))
        self.assertEqual(self.calls, [("select", "ev1")])

    def test_play_without_index_busy(self) -> None:
        self.root._overlay.card = self.card
        self.root._overlay_visible = True
        code, body = self.root.remote_play("ev1")
        self.assertEqual((code, body["error"]), (409, "busy"))

    def test_status_idle_has_no_stream_index(self) -> None:
        self.assertIsNone(self.root.remote_status()["stream_index"])


if __name__ == "__main__":
    unittest.main()
