"""The small functions the rest of the drill is built on.

None of these reach AWS, and all of them sit in a path where a wrong answer is
quiet: a mis-parsed integer becomes a silently different poll budget, and a
timestamp that fails to parse becomes a recovery measurement of None that is
reported as "unknown" rather than as an error.
"""

from __future__ import annotations

from datetime import datetime, timedelta, timezone

import pytest


class TestEnvBool:
    @pytest.mark.parametrize("raw", ["1", "true", "TRUE", "True", "yes", "on", " true "])
    def test_truthy_spellings(self, handler_module, monkeypatch, raw):
        monkeypatch.setenv("ALLOW_FAILOVER", raw)
        assert handler_module._env_bool("ALLOW_FAILOVER") is True

    @pytest.mark.parametrize("raw", ["0", "false", "no", "off", "maybe", "2"])
    def test_anything_else_is_false(self, handler_module, monkeypatch, raw):
        monkeypatch.setenv("ALLOW_FAILOVER", raw)
        assert handler_module._env_bool("ALLOW_FAILOVER") is False

    def test_unset_uses_the_default(self, handler_module):
        assert handler_module._env_bool("ALLOW_FAILOVER") is False
        assert handler_module._env_bool("ALLOW_FAILOVER", default=True) is True

    def test_empty_string_is_unset(self, handler_module, monkeypatch):
        # The module passes "false" explicitly, but an operator editing the
        # console leaves an empty string behind, which must not read as armed.
        monkeypatch.setenv("ALLOW_FAILOVER", "")
        assert handler_module._env_bool("ALLOW_FAILOVER") is False
        assert handler_module._env_bool("ALLOW_FAILOVER", default=True) is True


class TestEnvInt:
    def test_reads_an_integer(self, handler_module, monkeypatch):
        monkeypatch.setenv("MAX_POLL_ATTEMPTS", "12")
        assert handler_module._env_int("MAX_POLL_ATTEMPTS", 40) == 12

    def test_unset_uses_the_default(self, handler_module):
        assert handler_module._env_int("MAX_POLL_ATTEMPTS", 40) == 40

    @pytest.mark.parametrize("raw", ["", "  ", "forty", "12.5", "1,000"])
    def test_unparseable_falls_back_rather_than_raising(
        self, handler_module, monkeypatch, raw
    ):
        monkeypatch.setenv("MAX_POLL_ATTEMPTS", raw)
        assert handler_module._env_int("MAX_POLL_ATTEMPTS", 40) == 40

    def test_negative_values_are_returned_verbatim(self, handler_module, monkeypatch):
        # The helper does not clamp; the callers do, and the tests below check
        # that they actually do.
        monkeypatch.setenv("MINIMUM_MEMBERS", "-3")
        assert handler_module._env_int("MINIMUM_MEMBERS", 2) == -3


class TestEnvStr:
    def test_reads_and_strips(self, handler_module, monkeypatch):
        monkeypatch.setenv("TARGET_INSTANCE", "  orders-2  ")
        assert handler_module._env_str("TARGET_INSTANCE") == "orders-2"

    def test_empty_is_treated_as_unset(self, handler_module, monkeypatch):
        # This is load-bearing: the module writes an empty string when no target
        # is configured, because a Lambda environment cannot hold a null. An
        # empty string read as a target would be looked up as a member name and
        # fail the drill.
        monkeypatch.setenv("TARGET_INSTANCE", "")
        assert handler_module._env_str("TARGET_INSTANCE") is None

    def test_whitespace_only_is_treated_as_unset(self, handler_module, monkeypatch):
        monkeypatch.setenv("TARGET_INSTANCE", "   ")
        assert handler_module._env_str("TARGET_INSTANCE") is None

    def test_default_is_returned_when_unset(self, handler_module):
        assert handler_module._env_str("METRIC_NAMESPACE", "Fallback") == "Fallback"


class TestTimestamps:
    def test_iso_is_utc_and_z_suffixed(self, handler_module):
        moment = datetime(2026, 3, 4, 5, 6, 7, 890000, tzinfo=timezone.utc)
        assert handler_module._iso(moment) == "2026-03-04T05:06:07Z"

    def test_non_utc_input_is_normalised(self, handler_module):
        moment = datetime(
            2026, 3, 4, 7, 6, 7, tzinfo=timezone(timedelta(hours=2))
        )
        assert handler_module._iso(moment) == "2026-03-04T05:06:07Z"

    def test_round_trips_its_own_output(self, handler_module):
        moment = handler_module._now()
        parsed = handler_module._parse_iso(handler_module._iso(moment))
        assert parsed is not None
        assert abs((parsed - moment).total_seconds()) < 1.0

    @pytest.mark.parametrize("raw", [None, "", "not-a-timestamp", "2026-13-40T99:99:99Z"])
    def test_unparseable_returns_none_rather_than_raising(self, handler_module, raw):
        assert handler_module._parse_iso(raw) is None

    def test_elapsed_is_rounded_to_one_decimal(self, handler_module):
        started = datetime(2026, 3, 4, 5, 0, 0, tzinfo=timezone.utc)
        now = started + timedelta(seconds=42.44)
        elapsed = handler_module._elapsed_seconds(handler_module._iso(started), now=now)
        assert elapsed == 42.4

    def test_elapsed_without_a_start_is_unknown_not_zero(self, handler_module):
        # Zero would be reported as an instant recovery, which is a far worse
        # answer than "unknown".
        assert handler_module._elapsed_seconds(None) is None
        assert handler_module._elapsed_seconds("nonsense") is None
