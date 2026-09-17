# Plugin requirements. `packer init packer/` installs these.
#
# The VMware plugin now lives in the vmware/ GitHub org (Broadcom maintains it);
# the VirtualBox plugin remains under hashicorp/.
packer {
  required_plugins {
    vmware = {
      version = ">= 2.1.0"
      source  = "github.com/vmware/vmware"
    }
    virtualbox = {
      version = ">= 1.1.0"
      source  = "github.com/hashicorp/virtualbox"
    }
    # Snapshot builder, not an ISO installer. It boots DigitalOcean's stock
    # cloud image, provisions it and images the result, so unlike the two above
    # it CANNOT repartition the root disk — there is no installer and no curtin
    # storage stage. The 21 mount/partition rules the ISO builds pass are
    # therefore out of reach on this path; /var/lib/docker gets its own LV from
    # an attached block volume at first boot instead. See docker-policy.sh.
    digitalocean = {
      version = ">= 1.4.1"
      source  = "github.com/digitalocean/digitalocean"
    }
  }
}
