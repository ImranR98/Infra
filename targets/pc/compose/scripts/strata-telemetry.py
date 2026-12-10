# STRATA_TELEMETRY_PATCH
#
# Appended to the stock server's serve/telemetry.py by strata-serve.sh.
# The Arc B390 is integrated: xe exposes no GPU hwmon temp/power sensors and an
# iGPU has no PCIe link. Fill the Monitor with the CPU package sensors (the GPU
# shares the package) and leave an explicit note for PCIe. No values are faked.

import glob as _strata_glob


def _strata_pkg_temp():
    for name in _strata_glob.glob("/sys/class/hwmon/hwmon*/name"):
        try:
            with open(name, encoding="ascii") as f:
                if f.read().strip() != "coretemp":
                    continue
        except OSError:
            continue
        base = os.path.dirname(name)
        for label in _strata_glob.glob(base + "/temp*_label"):
            try:
                with open(label, encoding="ascii") as f:
                    if not f.read().strip().lower().startswith("package"):
                        continue
                with open(label[:-6] + "_input", encoding="ascii") as f:
                    return int(f.read().strip()) / 1000.0
            except (OSError, ValueError):
                continue
        try:
            with open(base + "/temp1_input", encoding="ascii") as f:
                return int(f.read().strip()) / 1000.0
        except (OSError, ValueError):
            return None
    return None


def _strata_pkg_power(self):
    try:
        with open("/run/strata-powercap/intel-rapl/intel-rapl:0/energy_uj", encoding="ascii") as f:
            energy = int(f.read().strip())
    except (OSError, ValueError):
        return None
    now = time.time()
    prev = getattr(self, "_strata_pkg_prev", None)
    self._strata_pkg_prev = (now, energy)
    if prev and now > prev[0] and energy >= prev[1]:
        return (energy - prev[1]) / 1e6 / (now - prev[0])
    return None


def _strata_pkg_limit():
    for name in ("constraint_0_power_limit_uw", "constraint_0_max_power_uw"):
        try:
            with open("/run/strata-powercap/intel-rapl/intel-rapl:0/" + name, encoding="ascii") as f:
                value = int(f.read().strip())
            if value > 0:
                return value / 1e6
        except (OSError, ValueError):
            continue
    return None


def _strata_package_gpu(self):
    return bool(getattr(self, "integrated", False)) or (
        getattr(self, "dev", None) and not getattr(self, "hwmon", None)
    )


_strata_orig_init = _Intel.__init__


def _strata_init(self, *args, **kwargs):
    _strata_orig_init(self, *args, **kwargs)
    if _strata_package_gpu(self):
        self._strata_pkg = True
        self._strata_pkg_prev = None
        self.note = (
            "integrated Intel GPU: temperature and power are the CPU package "
            "sensors; the GPU has no PCIe link"
        )


_Intel.__init__ = _strata_init
_strata_orig_read = _Intel.read


def _strata_name(self):
    name = _strata_orig_name(self)
    if getattr(self, "_strata_pkg", False):
        return name + " (package sensors)"
    return name


_strata_orig_name = _Intel.name
_Intel.name = _strata_name


def _strata_read(self):
    out = _strata_orig_read(self)
    if getattr(self, "_strata_pkg", False):
        if out.get("temp") is None:
            out["temp"] = _strata_pkg_temp()
        if out.get("power") is None:
            out["power"] = _strata_pkg_power(self)
        if out.get("power_limit") is None:
            out["power_limit"] = _strata_pkg_limit()
    return out


_Intel.read = _strata_read
