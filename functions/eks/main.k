import models.io.upbound.awsm.ec2.v1beta1 as ec2v1beta1
import models.io.upbound.awsm.eks.v1beta1 as eksv1beta1
import models.io.upbound.awsm.iam.v1beta1 as iamv1beta1
import models.io.crossplane.kubernetesm.v1alpha1 as k8sv1alpha1
import models.io.crossplane.helmm.v1beta1 as helmv1beta1
import regex
import crypto

oxr = option("params").oxr # observed composite resource
_ocds = option("params").ocds # observed composed resources
_dxr = option("params").dxr # desired composite resource
dcds = option("params").dcds # desired composed resources

params = oxr.spec.parameters

xrName = oxr.metadata.name

_externalNames = params.externalNames or {}

# Every composition-resource-name this function can emit. The AccessEntry and
# AccessPolicyAssociation names are sha256 digests derived from
# parameters.iam.principalArn, so the valid set depends on the caller and cannot
# be enumerated in the XRD schema - which is why externalNames is an open map and
# is validated here instead.
_principalArnForKeys = params?.iam?.principalArn or False
_accessExternalNameKeys = [
    crypto.sha256("accessEntry-{}".format(_principalArnForKeys)),
    crypto.sha256("accessPolicyAssociation-{}".format(_principalArnForKeys)),
] if _principalArnForKeys else []
_externalNameKeys = [
    "controlplaneRole",
    "kubernetesCluster",
    "clusterSecurityGroupImport",
    "kubernetesClusterAuth",
    "nodegroupRole",
    "nodeGroupPublic",
    "vpc-cni-addon",
    "ebsCSIDriverRole",
    "ebsCSIDriverPodIdentityAssociation",
    "aws-ebs-csi-driver-addon",
    "eks-pod-identity-agent-addon",
    "providerConfig-kubernetes",
    "providerConfig-helm",
] + _accessExternalNameKeys

# Fail loudly on an unknown key. Silently ignoring one would leave that resource
# unadopted and create a duplicate in AWS, the exact failure adoption prevents.
_unknownExternalNames = [k for k in _externalNames if k not in _externalNameKeys]

assert len(_unknownExternalNames) == 0, "spec.parameters.externalNames has unknown key(s) ${_unknownExternalNames}; valid keys for this EKS are ${_externalNameKeys}"

# Every composed resource routes its annotations through here, so injecting the
# external-name at this single point covers all of them. Three resources spread
# these annotations into a map of their own and then add keys after the spread
# (clusterSecurityGroupImport, and both ProviderConfigs); a later key wins in a
# KCL dict literal, which is deliberate - the cluster security group's observed
# id must override anything a caller injects.
_metadata = lambda name: str -> any {
    {
        annotations = {
            "krm.kcl.dev/composition-resource-name" = name
            if name in _externalNames:
                "crossplane.io/external-name" = _externalNames[name]
        }
    }
}

# Identity tags. This configuration's EKS cluster and IAM roles are
# name-as-identifier types, so their AWS identifier is whatever metadata.name
# Crossplane assigned - a random suffix unless spec.parameters.naming is
# Deterministic. A control plane holding no prior state therefore cannot find
# them again, and the PodIdentityAssociation's identifier is opaque even in
# principle. These two tags are the stable key: `ctp-id` says which EKS XR the
# resource belongs to, `ctp-resource` says which composed resource it is. A
# consumer discovers them with the Resource Groups Tagging API and feeds the
# result back through `externalNames` to adopt rather than duplicate.
#
# Note provider-upjet-aws already adds a `crossplane-name` tag, but its value is
# the randomly generated managed-resource name, so it cannot serve this purpose.
_identityTags = lambda name: str -> any {
    {
        "upbound.io/ctp-id" = params.id
        "upbound.io/ctp-resource" = name
    }
}

# Deterministic naming, opt-in. The EKS cluster and the IAM roles are
# name-as-identifier types and the node group is templated from
# {cluster_name}:{name}, so metadata.name IS the AWS identifier for all of them.
# Setting it makes adoption possible without any AWS query.
#
# DESTRUCTIVE to change on an existing cluster: Crossplane cannot rename a
# composed resource, so flipping to Deterministic deletes the live EKS cluster
# and builds a replacement. The Generated default exists to make sure a version
# bump alone can never do that.
_deterministic = (params.naming or "Generated") == "Deterministic"

_named = lambda compositionName: str, stableName: str -> any {
    _metadata(compositionName) | {
        if _deterministic:
            name = stableName
    }
}

ready = lambda o: any, statusPath = "atProvider" -> bool {
    status = o?.Resource?.status
    objstatus = status?.conditions or []
    len(objstatus) > 0 and all_true([c.status == "True" for c in objstatus]) and status and statusPath in status
}

exists: (str) -> bool = lambda o: str -> bool {
    resource = get(_ocds, o, {})
    resource != {}
}

get = lambda x: any, y: str, d: any -> any {
    """
            Get an item from a dictionary using a dot separated path.
            If the item is not found, return a default value.
            """
    p = regex.split(y, "\.")
    c = p[0]
    y = ".".join(p[1::])
    x[c] if len(p) == 1 and c in x else d if c not in x else get(x[c], y, d)
}

_defaults = {
    managementPolicies = params.managementPolicies or ["*"]
    if params.providerConfigName:
        providerConfigRef = {
            kind = "ProviderConfig"
            name = params.providerConfigName
        }
}

_items = []

_items += [
    iamv1beta1.Role {
        metadata = _named("controlplaneRole", "{}-eks-controlplane".format(params.id)) | {
            labels: {
                role = "controlplane"
            }
        }
        spec: _defaults | {
            forProvider = {
                forceDetachPolicies = True
                tags = _identityTags("controlplaneRole")
                managedPolicyArns = [
                    "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
                ]
                assumeRolePolicy = """{
    "Version": "2012-10-17",
    "Statement": [
        {
            "Effect": "Allow",
            "Principal": {
                "Service": [
                    "eks.amazonaws.com"
                ]
            },
            "Action": [
                "sts:AssumeRole"
            ]
        }
    ]
  }
"""
            }
        }
    }
    eksv1beta1.Cluster {
        metadata = _named("kubernetesCluster", "{}-eks".format(params.id))
        spec: _defaults | {
            # Create-only and never read back, so an adopted cluster observes
            # False against a schema default of True. In forProvider that
            # replace-diff never resolves and stalls the sequence below at
            # kubernetesClusterAuth; upjet filters init-exclusive keys out of
            # the update diff, so keep it here only.
            initProvider = {
                bootstrapSelfManagedAddons = True
            }
            forProvider = {
                region = params.region
                tags = _identityTags("kubernetesCluster")
                version = params.version
                accessConfig = {
                    authenticationMode = params.accessConfig.authenticationMode
                    bootstrapClusterCreatorAdminPermissions = params.accessConfig.bootstrapClusterCreatorAdminPermissions
                }
                roleArnSelector = {
                    matchControllerRef = True
                    matchLabels = {
                        role = "controlplane"
                    }
                }
                vpcConfig = {
                    endpointPrivateAccess = True
                    subnetIdSelector.matchLabels = {
                        "networks.aws.platform.upbound.io/network-id" = params.id
                        access = "public"
                    }
                }
            }
        }
    }
]

clusterSecurityGroupId = _ocds?.kubernetesCluster?.Resource?.status?.atProvider?.vpcConfig?.clusterSecurityGroupId or False
if clusterSecurityGroupId:
    _items += [
        ec2v1beta1.SecurityGroup {
            metadata = {
                annotations = {
                    **_metadata("clusterSecurityGroupImport").annotations
                    "crossplane.io/external-name" = clusterSecurityGroupId
                }
            }
            spec: _defaults | {
                forProvider = {
                    region = params.region
                    tags = {
                        "eks.aws.platform.upbound.io/discovery" = params.id
                    }
                }
            }
        }
    ]

if ready(get(_ocds, "kubernetesCluster", "")) or exists("kubernetesClusterAuth"):
    _items += [
        eksv1beta1.ClusterAuth {
            metadata = _metadata("kubernetesClusterAuth")
            # managementPolicies is pinned to the default and deliberately
            # overrides _defaults - do not "tidy" this back to inheriting it.
            # ClusterAuth's controller in provider-upjet-aws is hand-written
            # (aws_eks_cluster_auth is a Terraform data source, not a resource,
            # so it only mints a token) and it never passes
            # managed.WithManagementPolicies() to managed.NewReconciler. The
            # option is therefore absent at compile time and no provider flag or
            # DeploymentRuntimeConfig can turn it on, so any non-default value is
            # rejected outright with "spec.managementPolicies is set to a
            # non-default value but the feature is not enabled" and the resource
            # never syncs - which starves every downstream consumer of the
            # {id}-ekscluster kubeconfig secret. Pinning it costs nothing: there
            # is no external AWS state to orphan here, only a connection secret,
            # and the controller's Delete is a no-op.
            spec: _defaults | {
                managementPolicies = ["*"]
                forProvider = {
                    region = params.region
                    clusterNameSelector.matchControllerRef = True
                }
                writeConnectionSecretToRef = {
                    name = "{}-ekscluster".format(params.id)
                }
            }
        }
    ]

_items += [
    iamv1beta1.Role {
        metadata = _named("nodegroupRole", "{}-eks-nodegroup".format(params.id)) | {
            labels = {
                role = "nodegroup"
            }
        }
        spec: _defaults | {
            forProvider = {
                forceDetachPolicies = True
                tags = _identityTags("nodegroupRole")
                managedPolicyArns = [
                    "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy"
                    "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy"
                    "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
                    "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
                ]
                assumeRolePolicy = """{
    "Version": "2012-10-17",
    "Statement": [
        {
            "Effect": "Allow",
            "Principal": {
                "Service": [
                    "ec2.amazonaws.com"
                ]
            },
            "Action": [
                "sts:AssumeRole"
            ]
        }
    ]
  }
"""
            }
        }
    }
]

nodeCount = oxr.spec.parameters.nodes.count or ""
instanceType = oxr.spec.parameters.nodes.instanceType or ""

if ready(get(_ocds, "vpc-cni-addon", "")) or exists("nodeGroupPublic"):
    _items += [
        eksv1beta1.NodeGroup {
            metadata = _named("nodeGroupPublic", "{}-ng-public".format(params.id))
            spec: _defaults | {
                initProvider = {
                    scalingConfig = {
                        desiredSize = nodeCount
                    }
                }
                forProvider = {
                    region = params.region
                    tags = _identityTags("nodeGroupPublic")
                    clusterNameSelector.matchControllerRef = True
                    nodeRoleArnSelector = {
                        matchControllerRef = True
                        matchLabels = {
                            role = "nodegroup"
                        }
                    }
                    scalingConfig = {
                        maxSize = 100
                        minSize = 1
                    }
                    instanceTypes = [instanceType]
                    subnetIdSelector.matchLabels = {
                        "networks.aws.platform.upbound.io/network-id" = params.id
                        access = "public"
                    }
                }
            }
        }
    ]

principalArn = oxr.spec?.parameters?.iam?.principalArn or False

if principalArn:
    _items += [
        eksv1beta1.AccessEntry {
            # force recreate when principalArn changes
            metadata = _metadata(crypto.sha256("accessEntry-{}".format(principalArn)))
            spec: _defaults | {
                forProvider = {
                    region = params.region
                    clusterNameSelector = {
                        matchControllerRef = True
                    }
                    type = "STANDARD"
                    principalArn = principalArn
                }
            }
        }
        eksv1beta1.AccessPolicyAssociation {
            # force recreate when principalArn changes
            metadata = _metadata(crypto.sha256("accessPolicyAssociation-{}".format(principalArn)))
            spec: _defaults | {
                forProvider = {
                    region = params.region
                    accessScope: {
                        type: "cluster"
                    }
                    clusterNameSelector = {
                        matchControllerRef = True
                    }
                    policyArn: "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
                    principalArnSelector = {
                        matchControllerRef = True
                    }
                }
            }
        }
    ]

if ready(get(_ocds, "kubernetesClusterAuth", {})) or exists("vpc-cni-addon"):
    _items += [
        eksv1beta1.Addon {
            metadata = _metadata("vpc-cni-addon")
            spec: _defaults | {
                forProvider = {
                    region = params.region
                    addonName = "vpc-cni"
                    clusterNameSelector.matchControllerRef = True
                    # see https://github.com/aws/amazon-vpc-cni-k8s/blob/master/README.md for different options
                    configurationValues: '{"env": {"AWS_VPC_K8S_CNI_CUSTOM_NETWORK_CFG":"false"}}'
                }
            }
        }
    ]

_items += [
    iamv1beta1.Role {
        metadata = _named("ebsCSIDriverRole", "{}-ebs-csi".format(params.id)) | {
            labels = {
                role = "ebs-csi-driver"
            }
        }
        spec: _defaults | {
            forProvider = {
                forceDetachPolicies = True
                tags = _identityTags("ebsCSIDriverRole")
                managedPolicyArns = [
                    "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
                ]
                assumeRolePolicy = """{
    "Version": "2012-10-17",
    "Statement": [
        {
            "Effect": "Allow",
            "Principal": {
                "Service": "pods.eks.amazonaws.com"
            },
            "Action": [
                "sts:AssumeRole",
                "sts:TagSession"
            ]
        }
    ]
}
"""
            }
        }
    }
]

_items += [
    eksv1beta1.PodIdentityAssociation {
        metadata = _metadata("ebsCSIDriverPodIdentityAssociation")
        spec: _defaults | {
            forProvider = {
                region = params.region
                tags = _identityTags("ebsCSIDriverPodIdentityAssociation")
                clusterNameSelector.matchControllerRef = True
                namespace = "kube-system"
                serviceAccount = "ebs-csi-controller-sa"
                roleArnSelector = {
                    matchControllerRef = True
                    matchLabels = {
                        role = "ebs-csi-driver"
                    }
                }
            }
        }
    }
]

if (ready(get(_ocds, "ebsCSIDriverPodIdentityAssociation", "")) and ready(get(_ocds, "nodeGroupPublic", ""))) or exists("aws-ebs-csi-driver-addon"):
    _items += [
        eksv1beta1.Addon {
            metadata = _metadata("aws-ebs-csi-driver-addon")
            spec: _defaults | {
                forProvider = {
                    region = params.region
                    addonName = "aws-ebs-csi-driver"
                    clusterNameSelector.matchControllerRef = True
                    configurationValues = '{"defaultStorageClass": {"enabled": true}}'
                }
            }
        }
    ]

if ready(get(_ocds, "nodeGroupPublic", "")) or exists("eks-pod-identity-agent-addon"):
    _items += [
        eksv1beta1.Addon {
            metadata = _metadata("eks-pod-identity-agent-addon")
            spec: _defaults | {
                forProvider = {
                    region = params.region
                    addonName = "eks-pod-identity-agent"
                    clusterNameSelector.matchControllerRef = True
                }
            }
        }
    ]

_items += [
    k8sv1alpha1.ProviderConfig {
        metadata = {
            name = params.id
            generateName = "{}-".format(params.id)
            annotations = {
                **_metadata("providerConfig-kubernetes").annotations
                "krm.kcl.dev/ready": "True"
            }
        }
        spec.credentials = {
            secretRef = {
                name = "{}-ekscluster".format(params.id)
                namespace = oxr.metadata.namespace
                key = "kubeconfig"
            }
            source = "Secret"
        }
    }
]

_items += [
    helmv1beta1.ProviderConfig {
        metadata = {
            name = params.id
            generateName = "{}-".format(params.id)
            annotations = {
                **_metadata("providerConfig-helm").annotations
                "krm.kcl.dev/ready": "True"
            }
        }
        spec.credentials = {
            secretRef = {
                name = "{}-ekscluster".format(params.id)
                namespace = oxr.metadata.namespace
                key = "kubeconfig"
            }
            source = "Secret"
        }
    }
]

# Deletion ordering. Every Release / Object that runs in this cluster uses one
# of the ProviderConfigs above, and a ProviderConfig can't be deleted while a
# managed resource still uses it. Keeping the cluster, the kubeconfig secret
# (written by kubernetesClusterAuth) and the nodes until both ProviderConfigs
# are gone therefore lets every in-cluster resource uninstall first, whoever
# composed it. Without this, the cluster goes first, those resources can no
# longer connect and hang in deletion, and cloud resources their workloads
# created (load balancers, security groups) leak and block VPC deletion.
# The EBS CSI driver (add-on, its pod identity and role, and the pod identity
# agent) stays too: it deletes the EBS volumes of PersistentVolumes that those
# resources delete, and leaves them behind once it's gone.
_usageOf = [
    {name = "kubernetesCluster", apiVersion = "eks.aws.m.upbound.io/v1beta1", kind = "Cluster"}
    {name = "kubernetesClusterAuth", apiVersion = "eks.aws.m.upbound.io/v1beta1", kind = "ClusterAuth"}
    {name = "nodeGroupPublic", apiVersion = "eks.aws.m.upbound.io/v1beta1", kind = "NodeGroup"}
    {name = "aws-ebs-csi-driver-addon", apiVersion = "eks.aws.m.upbound.io/v1beta1", kind = "Addon"}
    {name = "ebsCSIDriverPodIdentityAssociation", apiVersion = "eks.aws.m.upbound.io/v1beta1", kind = "PodIdentityAssociation"}
    {name = "ebsCSIDriverRole", apiVersion = "iam.aws.m.upbound.io/v1beta1", kind = "Role"}
    {name = "eks-pod-identity-agent-addon", apiVersion = "eks.aws.m.upbound.io/v1beta1", kind = "Addon"}
]
_usageBy = [
    {name = "providerConfig-helm", apiVersion = "helm.m.crossplane.io/v1beta1", kind = "ProviderConfig"}
    {name = "providerConfig-kubernetes", apiVersion = "kubernetes.m.crossplane.io/v1alpha1", kind = "ProviderConfig"}
]
# The loop variables must not be named `of` / `by`: KCL resolves an unquoted
# dict key that matches a variable in scope to that variable's value, which
# rendered both spec.of and spec.by under an empty key ("spec.: field not
# declared in schema"). The keys are quoted for the same reason.
_items += [
    {
        apiVersion = "protection.crossplane.io/v1beta1"
        kind = "Usage"
        metadata = _metadata("usage-{}-by-{}".format(used.name, user.name))
        spec = {
            replayDeletion = True
            reason = "{} must stay until every in-cluster resource using {} is deleted".format(used.name, user.name)
            "of" = {
                apiVersion = used.apiVersion
                kind = used.kind
                resourceRef = {name = _ocds[used.name].Resource.metadata.name}
            }
            "by" = {
                apiVersion = user.apiVersion
                kind = user.kind
                resourceRef = {name = _ocds[user.name].Resource.metadata.name}
            }
        }
    }
    # Only once the used resource is Ready (or its Usage exists): the Usage
    # labels it, and an update during its create can lose the create result
    # (crossplane.io/external-create-pending).
    for used in _usageOf for user in _usageBy if exists(used.name) and exists(user.name) \
        and (ready(get(_ocds, used.name, {})) or exists("usage-{}-by-{}".format(used.name, user.name)))
]

_items += [{
    apiVersion: "meta.krm.kcl.dev/v1alpha1"
    kind: "CompositeConnectionDetails"
    if "kubernetesClusterAuth" in _ocds:
        data: {
            kubeconfig = _ocds?.kubernetesClusterAuth?.ConnectionDetails?.kubeconfig
        }
    else:
        data: {}
}]

# Read the observed Cluster / NodeGroup atProvider blocks (None until they
# sync). Surfacing these on the EKS status lets higher-level configurations
# (e.g. configuration-aws-ctp) read the OIDC issuer, cluster ARN and running
# node instance type from the EKS XR instead of composing their own
# observe-only Cluster / NodeGroup managed resources.
_clusterAtProvider = _ocds["kubernetesCluster"]?.Resource?.status?.atProvider
_ngAtProvider = _ocds["nodeGroupPublic"]?.Resource?.status?.atProvider

_identity = _clusterAtProvider?.identity or []
_oidcList = (_identity[0]?.oidc or []) if len(_identity) > 0 else []
_oidcIssuerUrl = (_oidcList[0]?.issuer or "") if len(_oidcList) > 0 else ""

_ngInstanceTypes = _ngAtProvider?.instanceTypes or []

# Update the dxr status.
_dxr = _dxr | {
    status: {
        eks: {
            clusterName: _ocds["kubernetesCluster"]?.Resource?.metadata?.name
            clusterArn: _clusterAtProvider?.arn
            oidcIssuerUrl: _oidcIssuerUrl
            nodeGroupArn: _ngAtProvider?.arn
            nodeGroup: {
                instanceType: _ngInstanceTypes[0] if len(_ngInstanceTypes) > 0 else ""
            }
        }
    }
}

_items += [_dxr]

items = _items