"""Internal IAQ categorization, worst-parameter aggregation, and hysteresis alert logic."""

from __future__ import annotations

from dataclasses import dataclass, field
from typing import Any, Dict, List, Literal, Optional, Tuple

from app.config import load_thresholds

CategoryLiteral = Literal["Baik", "Sedang", "Buruk"]

CATEGORY_RANK: Dict[CategoryLiteral, int] = {
    "Baik": 0,
    "Sedang": 1,
    "Buruk": 2,
}
RANK_TO_CATEGORY: Dict[int, CategoryLiteral] = {
    0: "Baik",
    1: "Sedang",
    2: "Buruk",
}


def classify_parameter(
    param_key: str,
    value: Optional[float],
    thresholds: Optional[Dict[str, Any]] = None,
) -> CategoryLiteral:
    """
    Classify a single IAQ parameter according to the internal project scale:
      - CO2 / eCO2 (ppm):    Baik < 1000 | Sedang 1000-1500 | Buruk > 1500
      - Dust / PM2.5 (ug/m3): Baik < 35  | Sedang 35-75     | Buruk > 75
    """
    if value is None:
        return "Baik"
    params = (thresholds or load_thresholds())["parameters"]
    if param_key not in params:
        return "Baik"
    cfg = params[param_key]
    good_max = float(cfg["good_max"])
    moderate_max = float(cfg["moderate_max"])

    if value < good_max:
        return "Baik"
    if value <= moderate_max:
        return "Sedang"
    return "Buruk"


def evaluate_iaq(
    eco2_ppm: Optional[float] = None,
    dust_ugm3: Optional[float] = None,
    thresholds: Optional[Dict[str, Any]] = None,
) -> Tuple[CategoryLiteral, Dict[str, CategoryLiteral], List[str]]:
    """
    Compute overall IAQ category as the WORST category across active pollutant parameters
    (`eco2_ppm` from MH-Z19C and `dust_ugm3` from Sharp GP2Y1010AU0F).
    Returns (overall_category, per_parameter_categories, worst_trigger_keys).
    """
    th = thresholds or load_thresholds()
    inputs: Dict[str, Optional[float]] = {
        "eco2_ppm": eco2_ppm,
        "dust_ugm3": dust_ugm3,
    }

    per_param: Dict[str, CategoryLiteral] = {}
    worst_rank = 0
    for key, val in inputs.items():
        if val is None:
            continue
        cat = classify_parameter(key, val, th)
        per_param[key] = cat
        worst_rank = max(worst_rank, CATEGORY_RANK[cat])

    overall = RANK_TO_CATEGORY[worst_rank]
    triggers = [
        key
        for key, cat in per_param.items()
        if CATEGORY_RANK[cat] == worst_rank and worst_rank > 0
    ]
    return overall, per_param, triggers


@dataclass
class HysteresisAlertTracker:
    """
    Stateful per-device hysteresis evaluator matching ESP32 Task_Alert behavior.
    Prevents LED/alert chatter when readings oscillate near a threshold boundary.
    """

    param_ranks: Dict[str, int] = field(
        default_factory=lambda: {
            "eco2_ppm": 0,
            "dust_ugm3": 0,
        }
    )
    overall_rank: int = 0

    def _update_single(
        self,
        key: str,
        val: float,
        good_max: float,
        moderate_max: float,
        hyst: float,
    ) -> int:
        prev = self.param_ranks.get(key, 0)

        if prev == 0:
            if val > moderate_max:
                return 2
            if val >= good_max:
                return 1
            return 0

        if prev == 1:
            if val > moderate_max:
                return 2
            if val < (good_max - hyst):
                return 0
            return 1

        if val <= (moderate_max - hyst):
            if val < (good_max - hyst):
                return 0
            return 1
        return 2

    def update(
        self,
        values: Dict[str, Optional[float]],
        thresholds: Optional[Dict[str, Any]] = None,
    ) -> Tuple[CategoryLiteral, CategoryLiteral, bool, List[str]]:
        """
        Update state with new sensor readings.
        Returns (new_category, prev_category, changed, active_triggers).
        """
        th = thresholds or load_thresholds()
        params_cfg = th["parameters"]
        hyst_cfg = th.get("hysteresis", {})

        prev_overall = RANK_TO_CATEGORY[self.overall_rank]
        for key in ("eco2_ppm", "dust_ugm3"):
            raw_val = values.get(key)
            if raw_val is None or key not in params_cfg:
                continue
            self.param_ranks[key] = self._update_single(
                key=key,
                val=float(raw_val),
                good_max=float(params_cfg[key]["good_max"]),
                moderate_max=float(params_cfg[key]["moderate_max"]),
                hyst=float(hyst_cfg.get(key, 0.0)),
            )

        new_rank = max(self.param_ranks.values()) if self.param_ranks else 0
        changed = new_rank != self.overall_rank
        self.overall_rank = new_rank
        new_overall = RANK_TO_CATEGORY[new_rank]
        triggers = [
            k for k, r in self.param_ranks.items() if r == new_rank and new_rank > 0
        ]
        return new_overall, prev_overall, changed, triggers
