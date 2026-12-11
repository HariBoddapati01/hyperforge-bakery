packer {
  required_plugins {
    amazon = {
      source  = "github.com/hashicorp/amazon"
      version = "~> 1"
    }
  }
}

variable "aws_region" {
  type    = string
  default = "us-east-2"
}

# Enabling the Hyper-V role requires real virtualization extensions, so the
# bake itself must run on a .metal instance (slow + pricey — rebuild this AMI
# rarely, only when the base image or tooling changes).
variable "build_instance_type" {
  type    = string
  default = "m6i.metal"
}

source "amazon-ebs" "hyperv_host" {
  region        = var.aws_region
  instance_type = var.build_instance_type

  communicator   = "winrm"
  winrm_username = "Administrator"
  winrm_use_ssl  = true
  winrm_insecure = true

  source_ami_filter {
    filters = {
      name                = "Windows_Server-2022-English-Full-Base-*"
      root-device-type    = "ebs"
      virtualization-type = "hvm"
    }
    owners      = ["amazon"]
    most_recent = true
  }

  user_data_file = "${path.root}/bootstrap-winrm.ps1"
  ami_name       = "hyperforge-hyperv-host-{{timestamp}}"

  # The final provisioner runs Sysprep through EC2Launch, which shuts the
  # instance down itself. Packer waits for that stop instead of issuing its
  # own; it must not race the shutdown.
  disable_stop_instance = true

  tags = {
    project = "hyperforge"
    role    = "hyperv-host"
  }
}

build {
  sources = ["source.amazon-ebs.hyperv_host"]

  provisioner "powershell" {
    script = "${path.root}/provision.ps1"
  }

  # Hyper-V role install needs a reboot before the AMI is snapshotted.
  provisioner "windows-restart" {}

  provisioner "powershell" {
    inline = [
      "if ((Get-WindowsFeature Hyper-V).InstallState -ne 'Installed') { throw 'Hyper-V role not installed' }",
      "Write-Host 'Hyper-V role verified'",
    ]
  }

  # bootstrap-winrm.ps1 ran as this build instance's user data, and EC2Launch
  # v2 runs user data only on an instance's first boot. Snapshotting now would
  # bake that "already booted" state into the AMI: hosts launched from it would
  # skip hyperforge-core's userdata.ps1, so no guest would ever start and the
  # e2e leg would wait out its full timeout. Sysprep (generalize + EC2Launch
  # reset) re-arms first boot, along with a fresh hostname, SID, and random
  # Administrator password, then shuts the instance down for the snapshot.
  # This must stay the last provisioner: the WinRM session ends with it.
  provisioner "powershell" {
    inline = [
      "& \"$env:ProgramFiles\\Amazon\\EC2Launch\\ec2launch.exe\" sysprep --shutdown=true",
    ]
  }
}
