# DigitalOcean CIS-hardened Docker host for OpenEMR and Clinical Copilot.
#
# There is NO api_token here and there must never be one. The plugin reads
# DIGITALOCEAN_TOKEN from the environment, which is the only supported way to
# get a credential into this build — this repository does not hold secrets.
#
# There is also no iso_url/iso_checksum: the digitalocean builder starts from a
# published image slug, not installation media. The two variables are still
# required by the shared template, so they carry inert placeholders.

target       = "ubuntu2404"
vm_name      = "cis-docker-do"
variant      = "cis-docker"
profile_kind = "cis"

ssg_ds      = "ssg-ubuntu2404-ds.xml"
cis_profile = "xccdf_org.ssgproject.content_profile_cis_level1_server"

# Unused on this path. Present only because the shared template declares them
# without defaults, and Packer evaluates every variable in the directory even
# when -only selects a single build.
iso_url      = "none"
iso_checksum = "none"

# NOT credentials. The digitalocean build authenticates as root with the key DO
# injects, and none of its provisioners use `sudo -S`, so neither value is ever
# read on this path. They are set to a literal rather than given an empty
# default in the template on purpose: an empty default would let an ISO build
# that forgot its var-file run every provisioner with an empty sudo password
# and fail in a way that looks like something else.
ssh_password  = "unused-on-the-digitalocean-path"
root_password = "unused-on-the-digitalocean-path"

do_image  = "ubuntu-24-04-x64"
do_region = "nyc3"
# Matches the existing production Droplets (4096 MB / 2 vCPU / 80 GB). Sizing
# the BUILD droplet the same as the target avoids discovering at cutover that
# the image was assembled somewhere with more memory than it will ever run on.
do_size = "s-2vcpu-4gb"
do_tags = ["cis-hardened", "packer-build", "openemr"]
