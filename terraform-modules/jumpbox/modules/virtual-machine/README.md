# virtual-machine (vendored)

Vendored copy of the `Azure/virtual-machine/azurerm` module, version 2.0.0
([Azure/terraform-azurerm-virtual-machine@2.0.0](https://github.com/Azure/terraform-azurerm-virtual-machine/tree/2.0.0), MIT, see `LICENSE`).
Microsoft archived the repository and removed the module from the public Terraform registry, so `terraform init`
can no longer download it.

Only change against upstream: URL anchors (`...#section`) were removed from the documentation links in the
`description` strings of `variables.tf`, because the release bundle build strips everything after `#` from `.tf` files.
