// Fondation dev VMs on Azure: one resource group, two D8s_v4 machines (Linux and Windows 11)
// that host all Android and Windows development. No public inbound: SSH and RDP go through
// Tailscale. Each VM has a Standard public IP for outbound only (the closed NSG blocks inbound).
// Secrets arrive as @secure() parameters and are never stored in the repo.

@description('Region. westus3: Standard_D8s_v4 is open to this subscription there (D8s_v5 is refused).')
param location string = resourceGroup().location

@description('Administrator user name on both VMs.')
param adminUsername string = 'fondev'

@description('SSH public key for the Linux VM.')
param sshPublicKey string

@secure()
@description('Windows administrator password (from request_secret).')
param windowsAdminPassword string

@secure()
@description('Tailscale auth key used by the Linux VM on first boot. Empty: Tailscale is installed but not joined.')
param tailscaleAuthKey string = ''

@description('Entra object id of the operator (az ad signed-in-user show --query id -o tsv): gets Key Vault Secrets Officer.')
param operatorObjectId string

var vmSize = 'Standard_D8s_v4'
var linuxVmName = 'fondev-linux'
var windowsVmName = 'fondev-win'
var vmNames = [ linuxVmName, windowsVmName ]
var cloudInit = replace(loadTextContent('cloud-init-linux.yaml'), '__TS_AUTHKEY__', tailscaleAuthKey)

// Key Vault holding the Windows admin password (secret windows-admin-password, stored after deploy).
resource kv 'Microsoft.KeyVault/vaults@2023-07-01' = {
  name: 'fondev-kv-${substring(uniqueString(resourceGroup().id), 0, 6)}'
  location: location
  properties: {
    tenantId: subscription().tenantId
    sku: { family: 'A', name: 'standard' }
    enableRbacAuthorization: true
  }
}

// Key Vault Secrets Officer
resource kvOfficer 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: kv
  name: guid(kv.id, operatorObjectId, 'b86a8fe4-44ce-4948-aee5-eccb2c155cd7')
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'b86a8fe4-44ce-4948-aee5-eccb2c155cd7')
    principalId: operatorObjectId
    principalType: 'User'
  }
}

resource nsg 'Microsoft.Network/networkSecurityGroups@2024-01-01' = {
  name: 'fondev-nsg'
  location: location
  properties: {
    securityRules: [
      {
        name: 'DenyAllInbound'
        properties: {
          priority: 4096
          direction: 'Inbound'
          access: 'Deny'
          protocol: '*'
          sourceAddressPrefix: '*'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '*'
        }
      }
    ]
  }
}

resource vnet 'Microsoft.Network/virtualNetworks@2024-01-01' = {
  name: 'fondev-vnet'
  location: location
  properties: {
    addressSpace: { addressPrefixes: [ '10.60.0.0/16' ] }
    subnets: [
      {
        name: 'vms'
        properties: {
          addressPrefix: '10.60.1.0/24'
          networkSecurityGroup: { id: nsg.id }
        }
      }
    ]
  }
}

resource pips 'Microsoft.Network/publicIPAddresses@2024-01-01' = [for name in vmNames: {
  name: '${name}-pip'
  location: location
  sku: { name: 'Standard' }
  properties: { publicIPAllocationMethod: 'Static' }
}]

resource nics 'Microsoft.Network/networkInterfaces@2024-01-01' = [for (name, i) in vmNames: {
  name: '${name}-nic'
  location: location
  properties: {
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          subnet: { id: vnet.properties.subnets[0].id }
          privateIPAllocationMethod: 'Dynamic'
          publicIPAddress: { id: pips[i].id }
        }
      }
    ]
  }
}]

resource linuxVm 'Microsoft.Compute/virtualMachines@2024-07-01' = {
  name: linuxVmName
  location: location
  properties: {
    hardwareProfile: { vmSize: vmSize }
    securityProfile: {
      securityType: 'TrustedLaunch'
      uefiSettings: { secureBootEnabled: true, vTpmEnabled: true }
    }
    storageProfile: {
      imageReference: {
        publisher: 'Canonical'
        offer: 'ubuntu-24_04-lts'
        sku: 'server'
        version: 'latest'
      }
      osDisk: {
        createOption: 'FromImage'
        diskSizeGB: 256
        managedDisk: { storageAccountType: 'Premium_LRS' }
      }
    }
    osProfile: {
      computerName: linuxVmName
      adminUsername: adminUsername
      customData: base64(cloudInit)
      linuxConfiguration: {
        disablePasswordAuthentication: true
        ssh: {
          publicKeys: [
            { path: '/home/${adminUsername}/.ssh/authorized_keys', keyData: sshPublicKey }
          ]
        }
      }
    }
    networkProfile: { networkInterfaces: [ { id: nics[0].id } ] }
  }
}

resource windowsVm 'Microsoft.Compute/virtualMachines@2024-07-01' = {
  name: windowsVmName
  location: location
  properties: {
    hardwareProfile: { vmSize: vmSize }
    licenseType: 'Windows_Client'
    securityProfile: {
      securityType: 'TrustedLaunch'
      uefiSettings: { secureBootEnabled: true, vTpmEnabled: true }
    }
    storageProfile: {
      imageReference: {
        publisher: 'MicrosoftWindowsDesktop'
        offer: 'windows-11'
        sku: 'win11-24h2-pro'
        version: 'latest'
      }
      osDisk: {
        createOption: 'FromImage'
        diskSizeGB: 256
        managedDisk: { storageAccountType: 'Premium_LRS' }
      }
    }
    osProfile: {
      computerName: 'fondev-win'
      adminUsername: adminUsername
      adminPassword: windowsAdminPassword
      windowsConfiguration: { enableAutomaticUpdates: true, provisionVMAgent: true }
    }
    networkProfile: { networkInterfaces: [ { id: nics[1].id } ] }
  }
}

// Daily stop at 02:00 Pacific, one schedule per VM (the name is fixed by the resource type).
resource shutdowns 'Microsoft.DevTestLab/schedules@2018-09-15' = [for (name, i) in vmNames: {
  name: 'shutdown-computevm-${name}'
  location: location
  properties: {
    status: 'Enabled'
    taskType: 'ComputeVmShutdownTask'
    dailyRecurrence: { time: '0200' }
    timeZoneId: 'Pacific Standard Time'
    notificationSettings: { status: 'Disabled' }
    targetResourceId: i == 0 ? linuxVm.id : windowsVm.id
  }
}]

output linuxVmName string = linuxVm.name
output windowsVmName string = windowsVm.name
output keyVaultName string = kv.name
