package certs

// Shared with crates/fondation-remote/src/cloud_certs.rs and FondationKit tests:
// sign = bytes 0..31, noise = bytes 255..224.
const (
	ApprovalCodeVector = "QYBE-BVNM"
	DeviceIDVector     = "dev_630dcd2966c4336691125448"
)
