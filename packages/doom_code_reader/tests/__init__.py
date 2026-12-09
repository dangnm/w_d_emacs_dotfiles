"""Test suite for the Doom Code Reader engine."""

import os

# A request without a model uses DOOM_CODE_READER_MODEL when it is set. The tests expect the fake Claude CLI
# unless they name a model, so the variable is removed for the whole run. Left in place, a model set in the
# shell would send these tests to a real model API, with the real key.
os.environ.pop("DOOM_CODE_READER_MODEL", None)
