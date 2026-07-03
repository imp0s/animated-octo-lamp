// Quota guardrails (spec section 2), assigned at subscription scope so they
// cover the per-repo resource groups the provisioner creates later.
//
// Escape hatch: resources tagged `quota-exception = approved` bypass the deny
// rules. Grant that tag only through the platform team's change process.
//
// NOTE: validate the Microsoft.App policy aliases against the current
// platform before relying on these in production — alias coverage for
// Container Apps has historically lagged the resource provider.
targetScope = 'subscription'

var exceptionTag = 'quota-exception'

resource cpuMemPolicy 'Microsoft.Authorization/policyDefinitions@2023-04-01' = {
  name: 'deny-containerapp-oversized'
  properties: {
    displayName: 'Deny Container Apps over 0.5 vCPU / 1Gi per container'
    policyType: 'Custom'
    mode: 'All'
    policyRule: {
      if: {
        allOf: [
          { field: 'type', equals: 'Microsoft.App/containerApps' }
          { field: 'tags[${exceptionTag}]', notEquals: 'approved' }
          {
            anyOf: [
              {
                count: {
                  field: 'Microsoft.App/containerApps/template.containers[*]'
                  where: {
                    field: 'Microsoft.App/containerApps/template.containers[*].resources.cpu'
                    greater: '[float(0.5)]'
                  }
                }
                greater: 0
              }
              {
                count: {
                  field: 'Microsoft.App/containerApps/template.containers[*]'
                  where: {
                    field: 'Microsoft.App/containerApps/template.containers[*].resources.memory'
                    notIn: ['0.5Gi', '1Gi']
                  }
                }
                greater: 0
              }
            ]
          }
        ]
      }
      then: { effect: 'deny' }
    }
  }
}

resource replicaPolicy 'Microsoft.Authorization/policyDefinitions@2023-04-01' = {
  name: 'deny-containerapp-maxreplicas'
  properties: {
    displayName: 'Deny Container Apps with maxReplicas > 5'
    policyType: 'Custom'
    mode: 'All'
    policyRule: {
      if: {
        allOf: [
          { field: 'type', equals: 'Microsoft.App/containerApps' }
          { field: 'tags[${exceptionTag}]', notEquals: 'approved' }
          {
            field: 'Microsoft.App/containerApps/template.scale.maxReplicas'
            greater: 5
          }
        ]
      }
      then: { effect: 'deny' }
    }
  }
}

resource cpuMemAssignment 'Microsoft.Authorization/policyAssignments@2024-04-01' = {
  name: 'deny-oversized-apps'
  properties: {
    displayName: 'Citizen dev platform: per-container CPU/memory cap'
    policyDefinitionId: cpuMemPolicy.id
    enforcementMode: 'Default'
  }
}

resource replicaAssignment 'Microsoft.Authorization/policyAssignments@2024-04-01' = {
  name: 'deny-excess-replicas'
  properties: {
    displayName: 'Citizen dev platform: maxReplicas cap'
    policyDefinitionId: replicaPolicy.id
    enforcementMode: 'Default'
  }
}
