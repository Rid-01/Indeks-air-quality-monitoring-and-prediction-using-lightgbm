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
      - eCO2 (ppm):   Baik < 1000 | Sedang 1000-1500 | Buruk > 1500
      - TVOC (ppb):   Baik < 220  | Sedang 220-660   | Buruk > 660
      - Dust (ug/m3): Baik < 35   | Sedang 35-75     | Buruk > 75
      - AQI-UBA:      Baik 1-2    | Sedang 3         | Buruk 4-5
    """
    if value is None:
        return "Baik"
    cfg = (thresholds or load_thresholds())["parameters"][param_key]
    good_max = float(cfg["good_max"])
    moderate_max = float(cfg["moderate_max"])

    if param_key == "aqi_uba":
        # Discrete 1..5 index: 1-2 is Baik, 3 is Sedang, 4-5 is Buruk
        if value <= good_max:
            return "Baik"
        if value <= moderate_max:
            return "Sedang"
        return "Buruk"

    # Continuous physical estimates: strictly < good_max is Baik
    if value < good_max:
        return "Baik"
    if value <= moderate_max:
        return "Sedang"
    return "Buruk"


def evaluate_iaq(
    eco2_ppm: Optional[float] = None,
    tvoc_ppb: Optional[float] = None,
    dust_ugm3: Optional[float] = None,
    aqi_uba: Optional[int] = None,
    thresholds: Optional[Dict[str, Any]] = None,
) -> Tuple[CategoryLiteral, Dict[str, CategoryLiteral], List[str]]:
    """
    Compute overall IAQ category as the WORST category across all supplied parameters.
    Returns (overall_category, per_parameter_categories, worst_trigger_keys).
    """
    th = thresholds or load_thresholds()
    inputs: Dict[str, Optional[float]] = {
        "eco2_ppm": eco2_ppm,
        "tvoc_ppb": tvoc_ppb,
        "dust_ugm3": dust_ugm3,
        "aqi_uba": float(aqi_uba) if aqi_uba is not None else None,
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


def derive_ens160_aqi_uba(eco2_ppm: float, tvoc_ppb: float) -> int:
    """
    Derive realistic ScioSense ENS160 AQI-UBA rating (1..5) from TVOC & eCO2.
    Follows the German Federal Environmental Agency (UBA) indoor TVOC guideline bands.
    """
    if tvoc_ppb < 65:
        tvoc_idx = 1
    elif tvoc_ppb < 220:
        tvoc_idx = 2
    elif tvoc_ppb <= 660:
        tvoc_idx = 3
    elif tvoc_ppb <= 2200:
        tvoc_idx = 4
    else:
        tvoc_idx = 5

    if eco2_ppm < 600:
        eco2_idx = 1
    elif eco2_ppm < 1000:
        eco2_idx = 2
    elif eco2_ppm <= 1500:
        eco2_idx = 3
    elif eco2_ppm <= 2000:
        eco2_idx = 4
    else:
        eco2_idx = 5

    return int(max(tvoc_idx, eco2_idx))


@dataclass
class HysteresisAlertTracker:
    """
    Stateful per-device hysteresis evaluator matching ESP32 Task_Alert behavior.
    Prevents alert/buzzer chatter when readings oscillate near a threshold boundary.
    """

    param_ranks: Dict[str, int] = field(
        default_factory=lambda: {
            "eco2_ppm": 0,
            "tvoc_ppb": 0,
            "dust_ugm3": 0,
            "aqi_uba": 0,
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
        is_discrete = key == "aqi_uba"

        if prev == 0:
            # Currently Baik: escalate on threshold crossing
            if val > moderate_max:
                return 2
            if (val > good_max) if is_discrete else (val >= good_max):
                return 1
            return 0

        if prev == 1:
            # Currently Sedang: escalate immediately, de-escalate only below (good_max - hyst)
            if val > moderate_max:
                return 2
            lower_exit = good_max - hyst
            if (val <= lower_exit) if is_discrete else (val < lower_exit):
                return 0
            return 1

        # Currently Buruk (prev == 2): de-escalate only below (moderate_max - hyst)
        upper_exit = moderate_max - hyst
        if val <= upper_exit:
            lower_exit = good_max - hyst
            if (val <= lower_exit) if is_discrete else (val < lower_exit):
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
        for key in ("eco2_ppm", "tvoc_ppb", "dust_ugm3", "aqi_uba"):
            raw_val = values.get(key)
            if raw_val is None:
                continue
            self.param_ranks[key] = self._update_single(
                key=key,
                val=float(raw_val),
                good_max=float(params_cfg[key]["good_max"]),
                moderate_max=float(params_cfg[key]["moderate_max"]),
                hyst=float(hyst_cfg.get(key, 0.0)),
            )

        new_rank = max(self.param_ranks.values())
        changed = new_rank != self.overall_rank
        self.overall_rank = new_rank
        new_overall = RANK_TO_CATEGORY[new_rank]
        triggers = [
            k for k, r in self.param_ranks.items() if r == new_rank and new_rank > 0
        ]
        return new_overall, prev_overall, changed, triggers
