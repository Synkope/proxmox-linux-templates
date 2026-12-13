SCRIPT = ./import-cloud-template.sh
DISTROS = debian-12 debian-13 ubuntu-24.04 ubuntu-26.04 \
          fedora-43 fedora-44 almalinux-9 almalinux-10
FLAGS ?=

.PHONY: all test $(DISTROS)

all: $(DISTROS)

$(DISTROS): %: %-cloud.conf
	$(SCRIPT) -c $< $(FLAGS)

# Render and check every vendor snippet (no PVE needed).
test:
	shellcheck $(SCRIPT) tests/*.sh
	tests/render-vendor-data.sh
