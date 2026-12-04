ARCH := $(shell dpkg --print-architecture 2>/dev/null)

.PHONY: setup setup-apt setup-aravis setup-hwenc setup-tools setup-camera-net \
	aravis-install aravis-uninstall stream receive logs kill amcrest hotspot uwnet help

help:  ## list targets
	@awk 'BEGIN {FS = ":.*## "} /^[a-zA-Z0-9_-]+:.*## / {printf "  \033[36m%-18s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

# ---------------------------------------------------------------------------
# Setup: `make setup` does everything for the current machine (laptop or Pi).
# Each step is safe to re-run.
# ---------------------------------------------------------------------------

setup: setup-apt setup-aravis setup-hwenc setup-tools setup-camera-net  ## full setup for this machine (laptop or Pi)
	@echo "Setup complete ($(ARCH))."

GST_PACKAGES = libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev \
	libgstreamer-plugins-bad1.0-dev gstreamer1.0-plugins-base \
	gstreamer1.0-plugins-good gstreamer1.0-plugins-bad gstreamer1.0-plugins-ugly \
	gstreamer1.0-libav gstreamer1.0-tools gstreamer1.0-x gstreamer1.0-alsa \
	gstreamer1.0-gl gstreamer1.0-gtk3 gstreamer1.0-qt5 gstreamer1.0-pulseaudio \
	gstreamer1.0-rtsp

setup-apt:  ## apt install GStreamer and friends
	sudo apt update
	sudo apt install -y $(GST_PACKAGES) curl dnsmasq-base

# On arm64 (the Pi) the distro Aravis is too old, so use our CI-built .deb.
# Elsewhere (the laptop, Ubuntu 24.04) the distro one is new enough.
ifeq ($(ARCH),arm64)
setup-aravis: aravis-install  ## install Aravis (CI .deb on arm64, distro elsewhere)
else
setup-aravis:
	sudo apt install -y aravis-tools aravis-tools-cli gir1.2-aravis-0.8
endif

# Docker runs MediaMTX; uv runs the Python scripts.
setup-tools:  ## install docker and uv, then uv sync
	@command -v docker >/dev/null || sudo apt install -y docker.io
	@groups | grep -qw docker || { sudo usermod -aG docker $$USER; \
		echo "Added $$USER to the docker group: log out and back in."; }
	@command -v uv >/dev/null || curl -LsSf https://astral.sh/uv/install.sh | sh
	PATH="$$HOME/.local/bin:$$PATH" uv sync  # uv's installer puts it here

# Pi only: share the camera Ethernet port (DHCP for the Triton) on its own
# subnet, separate from the laptop hotspot's 10.42.0.0/24.
CAMERA_IFACE ?= enP3p49s0
CAMERA_SUBNET ?= 10.43.0.1/24
ifeq ($(ARCH),arm64)
setup-camera-net:  ## Pi: share the camera Ethernet port
	@if nmcli -t -f NAME con show | grep -qx lucid-vision; then \
		echo "lucid-vision connection already exists."; \
	else \
		sudo nmcli con add type ethernet ifname $(CAMERA_IFACE) con-name lucid-vision \
			ipv4.method shared ipv4.addresses $(CAMERA_SUBNET) \
			ipv6.method disabled connection.autoconnect-priority 10; \
	fi
	-sudo nmcli con up lucid-vision
else
setup-camera-net:
	@echo "Not arm64: skipping camera network setup (the laptop uses its own sharing)."
endif

# ---------------------------------------------------------------------------
# Aravis for the Pi. Ubuntu 22.04's 0.8.20 turns a Triton's "generic error"
# GVCP reply into a write_memory timeout; 0.8.30 handles it. The .deb is built
# by .github/workflows/aravis-arm64.yml (run it from the Actions tab) and
# replaces the distro libaravis/aravis-tools-cli packages.
# ---------------------------------------------------------------------------

ARAVIS_VERSION ?= 0.8.30
ARAVIS_DEB = aravis_$(ARAVIS_VERSION)_arm64.deb
ARAVIS_URL = https://github.com/WisconsinRobotics/wr-cameras/releases/download/aravis-$(ARAVIS_VERSION)/$(ARAVIS_DEB)

aravis-install:  ## Pi: install the CI-built Aravis .deb
	@if dpkg -s aravis-local 2>/dev/null | grep -qx "Version: $(ARAVIS_VERSION)"; then \
		echo "Aravis $(ARAVIS_VERSION) already installed."; \
	else \
		curl -fL -o /tmp/$(ARAVIS_DEB) $(ARAVIS_URL) && \
		sudo apt install -y /tmp/$(ARAVIS_DEB) && \
		rm -rf ~/.cache/gstreamer-1.0; \
	fi
	@gst-inspect-1.0 aravissrc | grep -E "Filename|Version"

aravis-uninstall:  ## go back to the distro Aravis packages
	sudo apt remove -y aravis-local
	sudo apt install -y aravis-tools-cli libaravis-0.8-0
	rm -rf ~/.cache/gstreamer-1.0

# ---------------------------------------------------------------------------
# Rockchip hardware H.264 encoder (mpph264enc) for the Orange Pi 5 Plus.
# Ubuntu doesn't package it; the plugin and its MPP/RGA libraries come from the
# ubuntu-rockchip multimedia PPA (jammy and noble, arm64). That PPA also ships
# Rockchip builds of some core GStreamer packages, which replace the distro
# ones. Skipped on non-Rockchip machines; streamer.py falls back to x264enc
# whenever the hardware encoder is missing or broken.
# ---------------------------------------------------------------------------

ROCKCHIP_PPA = ppa:jjriek/rockchip-multimedia

setup-hwenc:  ## Rockchip: install the mpph264enc hardware encoder
	@if ! grep -qa rockchip /proc/device-tree/compatible 2>/dev/null; then \
		echo "Not a Rockchip board: skipping the hardware encoder."; \
	elif gst-inspect-1.0 --exists mpph264enc; then \
		echo "mpph264enc already installed."; \
	else \
		sudo add-apt-repository -y $(ROCKCHIP_PPA) && \
		sudo apt update && \
		sudo apt install -y gstreamer1.0-rockchip1 && \
		rm -rf ~/.cache/gstreamer-1.0 && \
		gst-inspect-1.0 mpph264enc | grep -E "Filename|Version"; \
	fi
	@if grep -qa rockchip /proc/device-tree/compatible 2>/dev/null && [ ! -e /dev/mpp_service ]; then \
		echo "Warning: no /dev/mpp_service. This kernel lacks Rockchip's MPP driver (as mainline"; \
		echo "kernels do), so the hardware encoder won't work; use the vendor kernel."; \
	fi

# ---------------------------------------------------------------------------
# Running
# ---------------------------------------------------------------------------

# stream and receive start in the background and hand the terminal back; see
# run.sh. Everything they print goes to logs/. To run one in the foreground
# instead, use `uv run streamer.py` / `uv run receiver.py --ip ...`.

# FULL_RES=1: Tritons at full 1440x1080 instead of 640x480.
FULL_RES ?= 0
stream: streamer.py  ## start the streamer in the background (FULL_RES=1 for 1440x1080)
	@./run.sh start streamer streamer.py $(if $(filter 1,$(FULL_RES)),--full-res)

IP ?= 10.42.0.61
receive: receiver.py  ## start the receiver in the background (IP=...)
	@./run.sh start receiver receiver.py --ip $(IP)

logs:  ## tmux grid with a pane per log; panes appear as cameras connect
	@./run.sh logs

kill:  ## stop the streamer and receiver
	@./run.sh kill

amcrest: amcrest.py  ## run the Amcrest camera script with .env loaded
	set -a; . ./.env; set +a; uv run amcrest.py

hotspot:  ## connect to the laptop hotspot
	sudo nmcli dev wifi rescan
	sudo nmcli dev wifi connect "josephs-laptop"

uwnet:  ## connect to UWNet
	sudo nmcli dev wifi rescan
	sudo nmcli dev wifi connect "UWNet"
