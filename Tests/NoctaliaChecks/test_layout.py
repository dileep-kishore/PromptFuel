"""Exercise live-array edits independently from the shell process."""

import importlib.util
import tempfile
import unittest
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
from unittest.mock import patch

PATH = Path(__file__).resolve().parents[2] / "Scripts/noctalia-bar.py"
SPEC = importlib.util.spec_from_file_location("noctalia_bar", PATH)
assert SPEC and SPEC.loader
bar = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(bar)


class LayoutTests(unittest.TestCase):
    def test_forward_restore_and_intervening_changes(self) -> None:
        before = ["clock", "usage", "tray"]
        beside = bar.next_order("beside", before, "usage")
        self.assertEqual(beside, ["clock", "usage", bar.PROMPTFUEL, "tray"])
        self.assertEqual(bar.next_order("beside", beside, "usage"), beside)
        after = bar.next_order("replace", ["new", *beside], "usage")
        self.assertEqual(after, ["new", "clock", bar.PROMPTFUEL, "tray"])
        self.assertEqual(bar.next_order("replace", after, "usage"), after)
        restored = bar.next_order("restore", [*after, "battery"], "usage")
        self.assertEqual(restored, ["new", *before, "battery"])
        self.assertEqual(bar.next_order("restore", beside, "usage"), before)
        self.assertEqual(bar.next_order("restore", before, "usage"), before)

    def test_missing_ambiguous_or_moved_widgets(self) -> None:
        for action, items in [
            ("replace", ["usage"]),
            ("restore", []),
            ("beside", ["usage", "usage"]),
            ("replace", ["usage", "tray", bar.PROMPTFUEL]),
            ("restore", [bar.PROMPTFUEL, bar.PROMPTFUEL]),
        ]:
            with (
                self.subTest(action=action, items=items),
                self.assertRaises(bar.LayoutError),
            ):
                bar.next_order(action, items, "usage")

    def test_change_before_write_and_interrupted_install(self) -> None:
        with tempfile.TemporaryDirectory() as tmp, redirect_stdout(StringIO()):
            state = Path(tmp)
            with (
                patch.object(
                    bar, "definition", return_value='type = "ayagmar/headroom:usage"'
                ),
                patch.object(bar, "message") as ipc,
            ):
                with (
                    patch.object(
                        bar, "read_bar", side_effect=[["usage"], ["usage", "new"]]
                    ),
                    self.assertRaises(bar.LayoutError),
                ):
                    bar.configure("beside", "usage", state)
                ipc.assert_not_called()
                self.assertTrue((state / "bar-layout.json").is_file())
                after = ["usage", bar.PROMPTFUEL, "new"]
                with patch.object(
                    bar,
                    "read_bar",
                    side_effect=[["usage", "new"], ["usage", "new"], after],
                ):
                    bar.configure("beside", "usage", state)
                ipc.assert_called_once()
                with patch.object(
                    bar, "read_bar", side_effect=[after, after, ["usage", "new"]]
                ):
                    bar.configure("restore", "usage", state)
                self.assertFalse((state / "bar-layout.json").exists())

    def test_failed_cutover_restores_headroom_and_keeps_a_concurrent_widget(self) -> None:
        before = ["usage", bar.PROMPTFUEL, "tray"]
        observed = [bar.PROMPTFUEL, "tray", "battery"]
        restored = ["usage", "tray", "battery"]
        with tempfile.TemporaryDirectory() as tmp, redirect_stdout(StringIO()):
            state = Path(tmp)
            bar.save_receipt(state / "bar-layout.json", {"instance": "usage"})
            with (
                patch.object(bar, "definition", return_value="type = 'ayagmar/headroom:usage'"),
                patch.object(bar, "read_bar", side_effect=[before, before, observed, observed, restored]),
                patch.object(bar, "message") as ipc,
                self.assertRaisesRegex(bar.LayoutError, "Headroom is back"),
            ):
                bar.configure("replace", "usage", state)
            self.assertEqual(ipc.call_args.args, ("config-set", bar.BAR, '["usage", "tray", "battery"]'))

    def test_preexisting_promptfuel_is_never_claimed(self) -> None:
        with (
            tempfile.TemporaryDirectory() as tmp,
            patch.object(bar, "definition", return_value=""),
            patch.object(bar, "read_bar", return_value=["usage", bar.PROMPTFUEL]),
        ):
            with self.assertRaises(bar.LayoutError):
                bar.configure("beside", "usage", Path(tmp))
            self.assertFalse((Path(tmp) / "bar-layout.json").exists())
