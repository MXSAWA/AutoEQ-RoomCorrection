"""Select the standard Windows PortAudio DLL shipped in the packaged app."""

import os

os.environ.pop("SD_ENABLE_ASIO", None)
