"""
    This test suite validates the sequential creation and readiness of AWS EKS resources.
    Each test step incrementally adds resources and verifies their "Ready" condition
    before proceeding to the next.

    The resource creation flow is validated in the following order:

    Sequence 0 (created immediately):
    - kubernetesCluster
    - IAM roles (controlplane, nodegroup, ebs-csi-driver)
    - ebsCSIDriverPodIdentityAssociation (waits for role via selector)
    - providerConfigs

    Sequence 1 (after kubernetesCluster ready):
    - kubernetesClusterAuth

    Sequence 2 (after kubernetesClusterAuth ready):
    - vpc-cni-addon

    Sequence 3 (after vpc-cni-addon ready):
    - nodeGroupPublic

    Sequence 4 (after ebsCSIDriverPodIdentityAssociation AND nodeGroupPublic ready):
    - aws-ebs-csi-driver-addon
    - eks-pod-identity-agent-addon

    Each test (_test1 to _test5) adds new resources and ensures the previously created
    ones have reached a "Ready" status, enforcing the correct creation and dependency order.
"""

import models.io.upbound.awsm.eks.v1beta1 as eksv1beta1
import models.io.upbound.awsm.iam.v1beta1 as iamv1beta1
import models.io.upbound.dev.meta.v1alpha1 as metav1alpha1

import resources
import conditions

_spec = metav1alpha1.CompositionTest {
    spec = {
        compositionPath: "apis/eks/composition.yaml"
        xrPath: "examples/eks/eks-xr.yaml"
        xrdPath: "apis/eks/definition.yaml"
        timeoutSeconds: 60
        validate: False
    }
}

_test1 = metav1alpha1.CompositionTest {
    metadata.name: "sequence-0"
    **_spec
    spec.assertResources: [
        resources._xr
        resources._kubernetesCluster
        resources._roleControlPlane
        resources._roleNodeGroup
        resources._ebsCSIDriverRole
        resources._ebsCSIDriverPodIdentityAssociation
        resources._providerConfigHelm
        resources._providerConfigKubernetes
    ]
}

_test2 = metav1alpha1.CompositionTest {
    metadata.name: "sequence-0-cluster-ready"
    **_spec
    spec.observedResources: [
        eksv1beta1.Cluster {
            **resources._kubernetesCluster
            metadata: {
                name = "configuration-aws-eks-cluster"
                namespace = "default"
            }
            status: {
                atProvider:{
                    id: "test-kubernetes-cluster"
                }
                conditions: conditions._readyConditions
            }
        }
    ]
    spec.assertResources: _test1.spec.assertResources + [
        _kubernetesClusterAuth
    ]
}

_test3 = metav1alpha1.CompositionTest {
    metadata.name: "sequence-0-cluster-auth-ready"
    **_spec
    spec.observedResources: _test2.spec.observedResources + [
        eksv1beta1.ClusterAuth {
            **resources._kubernetesClusterAuth
            metadata: {
                name = "configuration-aws-eks-clusterauth"
                namespace = "default"
            }
            status: {
                atProvider: {
                    lastRefreshTime: "12345"
                }
                conditions: conditions._readyConditions
            }
        }
    ]
    spec.assertResources: _test2.spec.assertResources + [
        resources._vpcCniAddon
    ]
}

_test4 = metav1alpha1.CompositionTest {
    metadata.name: "sequence-0-vpc-cni-addon-ready"
    **_spec
    spec.observedResources: _test3.spec.observedResources + [
        eksv1beta1.Addon {
            **resources._vpcCniAddon
            metadata: {
                name = "configuration-aws-eks-vpccni"
                namespace = "default"
            }
            status: {
                atProvider:{
                    id: "test-vpc-cni-addon"
                }
                conditions: conditions._readyConditions
            }
        }
    ]
    spec.assertResources: _test3.spec.assertResources + [
        resources._nodeGroupPublic
    ]
}

_test5 = metav1alpha1.CompositionTest {
    metadata.name: "sequence-0-pod-identity-and-nodegroup-ready"
    **_spec
    spec.observedResources: _test4.spec.observedResources + [
        iamv1beta1.Role {
            **resources._ebsCSIDriverRole
            metadata: {
                name = "configuration-aws-eks-ebscsidriverrole"
                namespace = "default"
            }
            status: {
                atProvider:{
                    arn: "arn:aws:iam::123456789012:role/test-ebs-csi-driver-role"
                }
                conditions: conditions._readyConditions
            }
        }
        eksv1beta1.PodIdentityAssociation {
            **resources._ebsCSIDriverPodIdentityAssociation
            metadata: {
                name = "configuration-aws-eks-ebscsipodidentity"
                namespace = "default"
            }
            status: {
                atProvider:{
                    associationId: "test-pod-identity-association"
                }
                conditions: conditions._readyConditions
            }
        }
        eksv1beta1.NodeGroup {
            **resources._nodeGroupPublic
            metadata: {
                name = "configuration-aws-eks-nodegrouppublic"
                namespace = "default"
            }
            status: {
                atProvider:{
                    id: "test-nodegroup-public"
                }
                conditions: conditions._readyConditions
            }
        }
    ]
    spec.assertResources: _test4.spec.assertResources + [
        resources._awsEbsCsiDriverAddon
        resources._eksPodIdentityAgentAddon
    ]
}

# An existing add-on must keep being composed before the node group is ready,
# or adoption drops it and Crossplane creates a duplicate.
_test6 = metav1alpha1.CompositionTest {
    metadata.name: "pod-identity-agent-addon-survives-unready-nodegroup"
    **_spec
    spec.observedResources: [
        eksv1beta1.Addon {
            **resources._eksPodIdentityAgentAddon
            metadata: {
                name = "configuration-aws-eks-podidentityagent"
                namespace = "default"
            }
            status: {
                atProvider: {
                    id: "test-eks-pod-identity-agent-addon"
                }
                conditions: conditions._readyConditions
            }
        }
    ]
    spec.assertResources: [
        resources._eksPodIdentityAgentAddon
    ]
}

# Deletion ordering: once the ProviderConfigs and the cluster resources exist,
# the cluster, its kubeconfig (ClusterAuth), the node group and the EBS CSI
# driver are each guarded by both ProviderConfigs, so in-cluster Releases /
# Objects are deleted first.
_eks = "eks.aws.m.upbound.io/v1beta1"
_usedResources = [
    {name = "configuration-aws-eks-cluster", apiVersion = _eks, kind = "Cluster", resName = "kubernetesCluster"}
    {name = "configuration-aws-eks-clusterauth", apiVersion = _eks, kind = "ClusterAuth", resName = "kubernetesClusterAuth"}
    {name = "configuration-aws-eks-nodegrouppublic", apiVersion = _eks, kind = "NodeGroup", resName = "nodeGroupPublic"}
    # The EBS CSI driver deletes the volumes of deleted PersistentVolumes.
    {name = "configuration-aws-eks-ebscsi", apiVersion = _eks, kind = "Addon", resName = "aws-ebs-csi-driver-addon"}
    {name = "configuration-aws-eks-ebscsipodidentity", apiVersion = _eks, kind = "PodIdentityAssociation", resName = "ebsCSIDriverPodIdentityAssociation"}
    {name = "configuration-aws-eks-ebscsidriverrole", apiVersion = "iam.aws.m.upbound.io/v1beta1", kind = "Role", resName = "ebsCSIDriverRole"}
    {name = "configuration-aws-eks-podidentityagent", apiVersion = _eks, kind = "Addon", resName = "eks-pod-identity-agent-addon"}
]
_usingProviderConfigs = [
    {resName = "providerConfig-helm", apiVersion = "helm.m.crossplane.io/v1beta1"}
    {resName = "providerConfig-kubernetes", apiVersion = "kubernetes.m.crossplane.io/v1alpha1"}
]

_test7 = metav1alpha1.CompositionTest {
    metadata.name: "deletion-ordering-usages"
    **_spec
    spec.observedResources: _test5.spec.observedResources + [
        resources._providerConfigHelm | {metadata.namespace = "default"}
        resources._providerConfigKubernetes | {metadata.namespace = "default"}
        eksv1beta1.Addon {
            **resources._awsEbsCsiDriverAddon
            metadata: {name = "configuration-aws-eks-ebscsi", namespace = "default"}
            status: {atProvider: {id: "test-ebs-csi-addon"}, conditions: conditions._readyConditions}
        }
        eksv1beta1.Addon {
            **resources._eksPodIdentityAgentAddon
            metadata: {name = "configuration-aws-eks-podidentityagent", namespace = "default"}
            status: {atProvider: {id: "test-eks-pod-identity-agent-addon"}, conditions: conditions._readyConditions}
        }
    ]
    # Loop variables are not named `of` / `by`: KCL would resolve the unquoted
    # spec keys below to them, and the assertion would then match a malformed
    # Usage. The whole spec is asserted so no field can go missing unnoticed.
    spec.assertResources: [
        {
            apiVersion = "protection.crossplane.io/v1beta1"
            kind = "Usage"
            metadata.annotations = {
                "crossplane.io/composition-resource-name" = "usage-{}-by-{}".format(used.resName, user.resName)
            }
            spec = {
                replayDeletion = True
                reason = "{} must stay until every in-cluster resource using {} is deleted".format(used.resName, user.resName)
                "of" = {
                    apiVersion = used.apiVersion
                    kind = used.kind
                    resourceRef = {name = used.name}
                }
                "by" = {
                    apiVersion = user.apiVersion
                    kind = "ProviderConfig"
                    resourceRef = {name = "configuration-aws-eks"}
                }
            }
        }
        for used in _usedResources for user in _usingProviderConfigs
    ]
}

items = [_test1, _test2, _test3, _test4, _test5, _test6, _test7]
