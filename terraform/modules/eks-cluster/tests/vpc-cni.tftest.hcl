mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = { account_id = "111111111111" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws", dns_suffix = "amazonaws.com" }
  }
  mock_data "aws_region" {
    defaults = { region = "us-east-1" }
  }
}

variables {
  cluster_id                      = "eph-123456-fixture"
  vpc_id                          = "vpc-0123456789abcdef0"
  private_subnet_ids              = ["subnet-0123456789abcdef0", "subnet-0123456789abcdef1"]
  cluster_security_group_id       = "sg-0123456789abcdef0"
  vpc_endpoints_security_group_id = "sg-0123456789abcdef1"
}

run "regional_default" {
  command = plan

  assert {
    condition     = local.vpc_cni_configuration == null && var.vpc_cni_network_policy.addon_version == null
    error_message = "The default regional plan must leave VPC CNI configuration and version unspecified."
  }
}

run "management_default" {
  command = plan

  variables {
    hcp_slot_subnet_arns = { "01" = ["arn:aws:ec2:us-east-1:111111111111:subnet/subnet-0123456789abcdef2"] }
  }

  assert {
    condition = jsondecode(aws_eks_addon.vpc_cni.configuration_values) == {
      env = { WARM_ENI_TARGET = "0", WARM_IP_TARGET = "2", MINIMUM_IP_TARGET = "8" }
    }
    error_message = "The default management plan must keep the original warm IP configuration."
  }
}

run "management_standard_with_audit_logs" {
  command = plan

  variables {
    hcp_slot_subnet_arns = { "01" = ["arn:aws:ec2:us-east-1:111111111111:subnet/subnet-0123456789abcdef2"] }
    vpc_cni_network_policy = {
      enabled       = true
      decision_logs = true
      addon_version = "v1.23.3-eksbuild.3"
    }
  }

  assert {
    condition     = aws_eks_addon.vpc_cni.addon_version == "v1.23.3-eksbuild.3"
    error_message = "Enforcement must plan the exact user-specified EKS build."
  }

  assert {
    condition = jsondecode(aws_eks_addon.vpc_cni.configuration_values) == {
      enableNetworkPolicy = "true"
      nodeAgent = {
        enablePolicyEventLogs = "true"
        logLevel              = "debug"
      }
      env = {
        WARM_ENI_TARGET               = "0"
        WARM_IP_TARGET                = "2"
        MINIMUM_IP_TARGET             = "8"
        NETWORK_POLICY_ENFORCING_MODE = "standard"
      }
    }
    error_message = "Standard mode must enable decision logging and retain the HCP IP allocation settings."
  }
}

run "regional_strict" {
  command = plan

  variables {
    vpc_cni_network_policy = {
      enabled       = true
      mode          = "strict"
      addon_version = "v1.23.3-eksbuild.3"
    }
  }

  assert {
    condition     = jsondecode(aws_eks_addon.vpc_cni.configuration_values).env.NETWORK_POLICY_ENFORCING_MODE == "strict"
    error_message = "Strict mode must configure the VPC CNI startup mode."
  }
}

run "explicit_disable_with_pin" {
  command = plan

  variables {
    vpc_cni_network_policy = {
      addon_version = "v1.23.3-eksbuild.3"
    }
  }

  assert {
    condition     = jsondecode(aws_eks_addon.vpc_cni.configuration_values).enableNetworkPolicy == "false"
    error_message = "Keeping the pin while disabling enforcement must submit an explicit false configuration."
  }
}

run "reject_logging_without_enforcement" {
  command = plan

  variables {
    vpc_cni_network_policy = {
      decision_logs = true
    }
  }

  expect_failures = [var.vpc_cni_network_policy]
}

run "reject_enforcement_without_pin" {
  command = plan

  variables {
    vpc_cni_network_policy = {
      enabled = true
    }
  }

  expect_failures = [var.vpc_cni_network_policy]
}
