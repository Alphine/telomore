"""Comparison with the frozen golden arrays in ``fixtures/``.

The goldens were generated on Windows, and there the model must reproduce them bit for bit. Other platforms round some
floating-point operations differently in the last binary digit (CI on Linux, same numpy and scipy: 1 of 720 values off
by 1.3e-16 relative), so there a relative tolerance of 1e-12 applies. A change to the model moves values by far more.
"""

import sys

import numpy as np


def assert_golden(actual, golden):
    if sys.platform == "win32":
        np.testing.assert_array_equal(actual, golden)
    else:
        assert np.shape(actual) == np.shape(golden)
        np.testing.assert_allclose(actual, golden, rtol=1e-12, atol=0.0)
