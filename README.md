# Cross-Region disaster recovery for private Amazon MQ for RabbitMQ brokers

This repository automates the architecture described in the AWS blog post
*Build cross-Region disaster recovery for private Amazon MQ for RabbitMQ*. It provisions, in two
AWS Regions (Tokyo primary, Sydney standby by default), everything the manual
walkthrough builds:

- VPCs, subnets, and SSM-managed jump hosts in each Region
- Cross-Region VPC peering with routes and DNS resolution
- Private Amazon MQ for RabbitMQ brokers in each Region
- VPC Lattice Resource Gateway, Resource Configuration, and an AWS RAM Resource Share
- Association of the share with the standby broker (Amazon MQ Private Networking)
- RabbitMQ schema, message TTL policy, and federation, configured from the jump
  hosts (the brokers are private and never exposed publicly)

The blog walkthrough is the manual path, and this repository is the scripted path.
Both produce the same result. End to end, a run takes about 45–60 minutes.

![Cross-Region disaster recovery architecture using Amazon MQ Private Networking and cross-Region VPC peering](images/architecture.png)

> **Cost warning:** This sample creates billable resources in two AWS Regions,
> including two Amazon MQ brokers, Amazon EC2 jump hosts, VPC interface endpoints,
> VPC Lattice resources, and inter-Region data transfer. Run `./cleanup.sh` when
> you finish to avoid ongoing charges.

## Contents

- [Prerequisites](#prerequisites)
- [Configure](#configure)
- [Run it step by step](#run-it-step-by-step)
- [How the scripts deploy resources](#how-the-scripts-deploy-resources)
- [Design details](#design-details)
- [Failover in detail](#failover-in-detail)
- [Operational considerations](#operational-considerations)
- [Cost estimate](#cost-estimate)
- [Quotas](#quotas)
- [Next steps](#next-steps)
- [Troubleshooting](#troubleshooting)
- [Clean up](#clean-up)
- [Security](#security)

## Prerequisites

- **bash on macOS or Linux** (on Windows, use WSL). The scripts also use
  standard tools that ship with these systems, such as `sed`, `grep`, and
  `seq`.
- **AWS CLI v2, version 2.35.7 or later.** The `associate` step needs the
  `aws mq update-broker --resource-share-arns` parameter. Check with:

  ```bash
  aws --version
  aws mq update-broker help | grep -- --resource-share-arns   # should print a match
  ```

  If the second command prints nothing,
  [install or upgrade AWS CLI v2](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html)
  and make sure it is first on your `PATH`. A v1 install, for example from
  conda, can shadow v2.
- **AWS credentials** that can manage VPC, EC2, Amazon MQ, VPC Lattice, AWS RAM,
  IAM, and SSM in both Regions.
- **Python 3**, available as `python3`. Check with
  `python3 --version`. The scripts use it to JSON-encode SSM commands and
  URL-encode the federation credentials.
- **A broker password** in the `RABBITMQ_PASSWORD` environment variable:
  12-250 characters, with no commas or single quotes (`'`). You set it in
  [Run it step by step](#run-it-step-by-step). Use the same password for every
  step. The `brokers` step makes it the broker admin password, and later steps use it to call the RabbitMQ Management API.
  For production, store it in AWS Secrets Manager instead of an environment
  variable.
- **Region availability:** Private Networking is available only where Amazon VPC
  Lattice is available. Verify both Regions before deploying.
- **Engine version and TLS:** the scripts use RabbitMQ 4.3 only (pinned in
  `config.sh` and `broker.yaml`). RabbitMQ 4.x enforces TLS peer verification
  for federation, so the Resource Configuration sets the primary broker
  endpoint as the custom domain name.

## Configure

The defaults deploy a single-instance broker in each Region, with Tokyo as the
primary and Sydney as the standby. To change them, export any of these variables
before you run the scripts. See `config.sh` for the full list.

```bash
export PRIMARY_REGION=ap-northeast-1
export STANDBY_REGION=ap-southeast-2
export DEPLOYMENT_MODE=SINGLE_INSTANCE   # or CLUSTER_MULTI_AZ (3 nodes, ~3x cost)
export BROKER_INSTANCE_TYPE=mq.m7g.medium
```

The default `SINGLE_INSTANCE` keeps the demo cheap. The quorum-queue policy guidance in
[Why the TTL policy uses priority 2](#why-the-ttl-policy-uses-priority-2-step-8)
applies to `CLUSTER_MULTI_AZ`.

## Run it step by step

Each command maps to a step in the blog post. Prompt for the broker password so
that it isn't saved in your shell history.

```bash
git clone https://github.com/aws-samples/sample-amazon-private-rabbitmq-dr
cd sample-amazon-private-rabbitmq-dr/
read -rs -p "RabbitMQ password: " RABBITMQ_PASSWORD && export RABBITMQ_PASSWORD   # bash
# zsh: read -rs "RABBITMQ_PASSWORD?RabbitMQ password: " && export RABBITMQ_PASSWORD; echo

./deploy.sh network              # prereq: VPCs, jump hosts, peering, routes
./deploy.sh brokers              # prereq: private brokers in both Regions (~15-30 min)
./deploy.sh verify-connectivity  # Step 1
./deploy.sh private-networking   # Steps 2-4: gateway, configuration, RAM share
./deploy.sh associate            # Steps 5-6: associate share, reboot, fetch DNS name
./deploy.sh configure            # Steps 7-9: schema, TTL, federation
./deploy.sh test                 # Steps 10-11: federation status + replicate a message
```

Or run the whole flow at once:

```bash
./deploy.sh all
```

State (stack outputs, broker IDs, the private DNS name) is saved to
`.state/<project>.env` so each step can build on the previous one.

> **Important:** The state file contains your AWS account ID and resource IDs.
> Don't commit or share the `.state/` folder. `.gitignore` excludes it.

### What a successful run looks like

The `test` step prints the federation link status, publishes a test message on
the primary, and compares the queues. A successful run shows:

- Each federation upstream with status `running`, followed by the summary line `ACTIVE`
- The queue depth on both brokers increasing by 1 after the publish
- `MATCH: both brokers hold the identical message content`
- `TTL OK` for the message TTL on the standby queue

If the standby queue stays empty, see
[Troubleshooting](#the-standby-queue-stays-empty-step-11).

## How the scripts deploy resources

| Component | How it's created |
|---|---|
| VPCs, subnets, routing, jump hosts | CloudFormation (`network.yaml`) |
| RabbitMQ brokers | CloudFormation (`broker.yaml`) |
| VPC Lattice Resource Gateway and Resource Configuration, AWS RAM Resource Share | CloudFormation (`private-networking.yaml`) |
| Cross-Region VPC peering, acceptance, routes | CLI (cross-Region acceptance is not a CloudFormation operation) |
| Associate the AWS RAM Resource Share with the broker, and reboot | CLI (`AWS::AmazonMQ::Broker` doesn't expose `resourceShareArns`) |
| RabbitMQ schema, TTL, federation | CLI through the Management HTTP API, run on the jump hosts over SSM |

Jump hosts have no SSH key pair and no inbound ports.
The scripts run commands on them with SSM Run Command (`aws ssm send-command`),
which needs only the AWS CLI. The jump hosts sit in a private subnet with no public IP;
the VPC has SSM interface endpoints (`ssm`, `ssmmessages`, `ec2messages`) so
the SSM agent connects privately. There is no public subnet, internet
gateway, or NAT gateway, keeping the whole setup private.

The broker password is passed as a CloudFormation `NoEcho` parameter and used
in Management API calls on the jump hosts.

## Design details

The blog post keeps the walkthrough short. This section has the full detail behind each step.

### Using a separate bridge VPC (Architecture)

The Resource Gateway can live in a dedicated VPC in the standby Region that peers to VPC-A, instead of in VPC-B. Consider this pattern when:

- VPC-B is a shared production VPC where adding cross-Region peering requires heavy governance.
- VPC-B's CIDR overlaps with a CIDR in the primary Region, which blocks direct peering.
- You want one Resource Gateway VPC to serve multiple standby brokers in the Region.

The setup steps are otherwise identical. Use the bridge VPC wherever the steps reference VPC-B for the Resource Gateway.

### Security groups (Prerequisites)

| Source | Destination | Port | Purpose |
|---|---|---|---|
| VPC-B CIDR (Sydney) | Primary broker security group (Tokyo) | TCP 5671 | Federation traffic from standby to primary |
| VPC-A CIDR (Tokyo) | Standby broker security group (Sydney) | TCP 5671 | Reverse path for failback readiness |
| Your admin host CIDR | Both broker security groups | TCP 443 | RabbitMQ Management UI and HTTPS API |

The two 5671 rules are bidirectional by intent. The standby-to-primary path is what the walkthrough builds. Pre-provisioning the primary-to-standby path makes failback faster when the original primary recovers, and you can add it later. The 443 rule lets you reach `https://b-<broker-id>.mq.<region>.on.aws/` from a bastion host or another location that you use to administer the brokers. Open it only to the CIDRs that you administer from.

### Cross-Region peering checks (Prerequisites)

A peering connection in Active status isn't enough on its own. Confirm that:

- Route tables in VPC-B route VPC-A's CIDR through the peering connection.
- Route tables in VPC-A route VPC-B's CIDR through the peering connection.
- DNS resolution is configured on the peering connection in both directions.

Federation messages flow from primary to standby, but the standby opens the TCP session, so return traffic needs a route back.

### Resource Gateway settings (Step 2)

| Setting | Value |
|---|---|
| IP address type | IPv4 |
| Resource configuration DNS resolution | In VPC |
| VPC | VPC-B (or the bridge VPC) |
| IPv4 addresses per ENI | 16 (default) |
| Subnets | Subnets that share at least one Availability Zone (AZ) with the standby broker. Cluster brokers use every AZ, so any subnet works. For single-instance brokers, the subnet AZ must match the broker's AZ. |
| Security group | Outbound TCP 5671 to the VPC-A CIDR. VPC Lattice manages inbound rules for the PrivateLink path. |

### DNS name or IP address for the resource definition (Step 3)

Use the primary broker's DNS endpoint in the Resource Configuration, because it survives maintenance events. Cross-Region DNS resolution must work from VPC-B for this to be reachable. If it doesn't, you can use the primary broker's private IP address, but private IP addresses can change for cluster brokers during maintenance.

### AWS RAM Resource Share (Step 4)

- **External principals:** Amazon MQ can't use a Resource Share that's restricted to your organization (`AllowExternalPrincipals=false`), even when the broker and the Resource Configuration are in the same account. You don't need to list a principal for same-account use. The AWS CLI allows external principals by default, and `--allow-external-principals` makes it explicit.
- **Cross-account setups:** If the primary and standby brokers are in different accounts, add `--principals <destination-account-id>` to `aws ram create-resource-share`. The receiving account must accept the AWS RAM invitation before you continue.
- **Other resources in the share:** Amazon MQ only uses VPC Lattice Resource Configurations from a Resource Share. It ignores other resource types in the same share, and they don't count toward the broker quota.

### Reading `describe-shared-resources` output (Step 6)

Each item in `SharedResources` has a `Type` and a `Status`. The type is `RESOURCE_SHARE` for the AWS RAM share itself and `RESOURCE` for each VPC Lattice Resource Configuration in it. While Amazon MQ provisions the PrivateLink endpoint for a Resource Configuration, the `RESOURCE` entry reports `PENDING_CREATE`. Run the command again until every entry reports `AVAILABLE`.

The `DnsNames` array on the `RESOURCE` entry has two private DNS names that resolve to the same resource VPC endpoint:

- **VPC Lattice generated name** (`vpce-<vpce-id>.vpc-lattice-rsc.ap-southeast-2.on.aws`): always present and always usable.
- **Broker-shaped name** (`b-<broker-id>.mq.<destination-region>.on.aws`): present when the destination is another Amazon MQ broker. This name matches the certificate that the primary broker presents, so use it as the federation upstream host with RabbitMQ 4.3 TLS peer verification.

### TTL and RPO (Step 8)

Federation doesn't replicate acknowledgments, so messages that consumers already processed on the primary stay on the standby. A message TTL policy on the standby discards replicated messages after the TTL expires. The TTL value is a key factor in your recovery point objective (RPO):

| TTL value | RPO | Standby queue size | Duplication window on failover |
|---|---|---|---|
| 1 hour | Up to 1 hour of data loss | Small (only the last hour of messages) | Up to 1 hour of duplicates |
| 24 hours | Up to 24 hours of data loss | Larger (a full day of messages) | Up to 24 hours of duplicates |
| No TTL | No data loss if federation keeps up | Grows indefinitely | All messages since federation started |

![Active-passive disaster recovery with federation and TTL-based message expiry](images/federation-flow.png)

Choose a TTL that balances acceptable data loss against storage cost and your consumers' capacity to handle duplicates. Actual data loss also depends on federation lag.

### Why the TTL policy uses priority 2 (Step 8)

RabbitMQ applies only one regular policy to each queue, chosen by priority (highest wins). For cluster deployments, Amazon MQ creates a default priority-1 policy named `AWS-DEFAULT-QUORUM-QUEUES-POLICY-CLUSTER-MULTI-AZ` that applies to quorum queues. On a tie, the alphabetically first name wins, which is the AWS default. Setting `dr-message-ttl` to priority 2 means it applies to quorum queues such as `example_queue`.

On those queues, your priority-2 policy replaces the AWS default. If the default contributes settings that you want to keep (shown in its Definition column on the Policies page), copy those keys into `dr-message-ttl` alongside `message-ttl`. Classic queues aren't affected, because the AWS quorum-queue default doesn't apply to them. Use the same priority bump for any other custom regular policy that targets quorum queues on Amazon MQ.

On deployments other than Amazon MQ, the cleaner pattern is an [operator policy](https://www.rabbitmq.com/docs/policies) for the TTL, which merges with the regular policy instead of replacing it. Amazon MQ doesn't expose customer-created operator policies through the Management UI.

### Federation upstream parameters (Step 9a)

| Parameter | Value | Notes |
|---|---|---|
| Name | `dr-primary-upstream` | |
| URI | `amqps://<username>:<password>@<dns-name-from-step-6>:5671` | Use the broker-shaped DNS name. |
| Reconnect delay | `5` | Seconds to wait before reconnecting after a link failure |
| Acknowledgement mode | `on-confirm` | Waits for the standby to confirm receipt, which is safer for DR |

### Why exchange federation and not queue federation (Step 9b)

RabbitMQ federation behaves differently for exchanges and queues. [Exchange federation](https://www.rabbitmq.com/docs/federation) replicates the message stream from the upstream to downstreams, so every message published on the primary is copied to the standby. Both brokers hold a copy, which is what DR requires.

[Queue federation](https://www.rabbitmq.com/docs/federated-queues) moves messages toward local consumers instead. A downstream queue pulls from the upstream queue when the downstream has consumers attached. That's a load-balancing pattern for work queues, not replication. If you enabled queue federation here, a consumer attached to the standby during failover, testing, or by accident would drain messages out of the primary. For active-passive DR, use exchange federation only.

## Failover in detail

![Message and traffic flow during normal operation and after failover](images/failover-flow.png)

1. **Detect the failure.** Monitor the primary broker with Amazon CloudWatch metrics such as `RabbitMQMemUsed` and `MessageCount`, and create a CloudWatch alarm that treats missing data as breaching, so that the alarm fires when the broker stops reporting metrics and the on-call team is paged before customers notice. Run detection from outside the primary Region.
2. **Redirect traffic.** Point producers and consumers at the standby in ap-southeast-2. This can be an application configuration change, a DNS update, or Amazon Route 53 health checks with failover routing for automated failover.
3. **Handle duplicates.** Consumers on the standby see messages that the primary already processed. Idempotent processing or external deduplication keeps this from causing business-level issues.
4. **Treat the standby as the new primary.** Federation links from the old primary break because the primary is down, which is expected.
5. **Plan the primary's recovery.** You can fail back by re-establishing federation from the recovered primary as the downstream toward the now-active standby, and then redirecting traffic to the recovered primary. This reversal needs Private Networking in the opposite direction (a Resource Gateway in ap-northeast-1 reaching ap-southeast-2), so provision both directions if fast failback matters. Or you can promote the standby permanently and create a new standby in another Region or in the recovered Region.

Drill the failover on a regular schedule, for example quarterly, in a non-production environment or a maintenance window. A drill confirms that DNS or application redirects complete within your recovery time objective (RTO), that consumers handle the duplicates they receive within the TTL window, and that the on-call team knows the steps before a real incident. Treat gaps that the drill surfaces, such as outdated runbooks or long DNS TTLs, as findings to fix before the next drill.

## Operational considerations

| Topic | Detail |
|---|---|
| RPO | Determined largely by the TTL on the standby. A 24-hour TTL means up to 24 hours of messages might be redelivered as duplicates, and no more than 24 hours of data is lost if federation was keeping up. Actual data loss depends on federation lag. |
| RTO | Determined by how fast you can redirect traffic. With Amazon Route 53 failover routing, this is typically minutes. Manual DNS changes take longer. |
| Federation lag | Monitor the federation link status and message rates. If the standby falls behind, your effective RPO increases. Amazon CloudWatch metrics on both brokers help track this. |
| Schema sync | Federation replicates messages, not schema. Exchanges, queues, bindings, users, and policies must exist on both brokers before federation starts, or replicated messages have nowhere to land on the standby. Use RabbitMQ definitions export and import on a schedule to keep the schemas in sync. |
| Queue growth on standby | Without a TTL, standby queues grow indefinitely. With a TTL, they're bounded. You can also use queue length limits as an additional safeguard. |
| Adding Resource Configurations | Amazon MQ doesn't detect changes to the AWS RAM Resource Share until you reboot the standby broker. |
| Removing Resource Configurations | Access is revoked immediately, and no reboot is needed. AWS RAM and VPC Lattice enforce this. |
| AZ alignment | The Resource Gateway must share at least one Availability Zone (AZ) with the standby broker. Cluster brokers use every AZ, so this is automatic. Single-instance brokers use only one AZ, so subnet selection on the Resource Gateway matters. |

## Cost estimate

As a rough model, the fixed monthly floor is the standby broker hours plus the VPC Lattice hourly charge. Federated message throughput drives the variable cost across two per-GB dimensions: cross-Region data transfer and VPC Lattice data processing. Estimate the variable side from your expected peak message rate and average message size, and then validate it with the [AWS Pricing Calculator](https://calculator.aws/) before you commit.

### Worked example: mq.m7g.medium cluster standby in Sydney

The following estimate sizes the additional monthly cost of adding a standby mq.m7g.medium RabbitMQ cluster in ap-southeast-2 (Sydney) to an existing primary in ap-northeast-1 (Tokyo). A cluster deployment is three broker nodes. The rates reflect the ap-southeast-2 Region and vary by Region, so confirm current figures on the [Amazon MQ pricing page](https://aws.amazon.com/amazon-mq/pricing/) and in the AWS Pricing Calculator before you budget.

Assumptions for this example: the standby broker hours and per-unit rates reflect an actual ap-southeast-2 deployment. The storage and traffic volumes are modeled from a representative production workload so that you can scale them to your own.

- **Workload:** a moderate transactional workload averaging about 40 messages per second at roughly 1 KB per message. Over a month, that's approximately 100 GB of message data federated from Tokyo to the standby in Sydney.
- **Standby cluster:** a 3-node mq.m7g.medium cluster running 24/7 (about 730 hours per month).
- **Standby storage:** with a 24-hour TTL, the standby holds at most a day of messages (about 3–4 GB of payload at this rate). Adding RabbitMQ on-disk overhead and quorum-queue replication across the three nodes, budget roughly 30 GB-month of billed storage.

| Component | Calculation | Approx. monthly |
|---|---|---|
| Standby broker hours | 730 hrs × ~$0.51/hr (3-node cluster rate) | ~$374 |
| Standby storage (Amazon EBS) | ~30 GB-month × ~$0.12/GB-month | ~$4 |
| Cross-Region data transfer | ~100 GB egress from Tokyo × ~$0.09/GB | ~$9 |
| VPC Lattice data processing | ~100 GB × ~$0.006/GB | ~$1 |
| AWS RAM | No additional charge | $0 |
| **Total additional** | | **~$388/month** |

Three takeaways hold regardless of the exact rates:

1. The standby broker hours dominate the bill (over 95% here), so right-sizing the standby instance is the biggest cost lever.
2. The data-movement charges (cross-Region transfer plus VPC Lattice processing) scale linearly with message volume. A workload ten times busier pushes those two lines to roughly $90 and $6, while the broker and storage lines barely move.
3. Cross-Region transfer is billed as egress from the primary Region (Tokyo), not the standby, because messages flow from primary to standby.

## Quotas

Amazon MQ enforces two quotas relevant to Private Networking:

| Resource | Limit per broker |
|---|---|
| AWS RAM Resource Shares associated | 10 |
| VPC Lattice Resource Configurations (total across all shares) | 100 |

The 100-configuration limit is the total across all associated shares, so you can have one share with 100 configurations or ten shares with ten each. Associating more AWS RAM Resource Shares than the limit causes the API call to fail. Resource Configurations beyond the limit don't fail the API call immediately. Instead, they appear as failed when you call `describe-shared-resources`.

## Next steps

After you have the DR setup running, consider these improvements:

- **Automate schema synchronization.** Use [RabbitMQ definitions export and import](https://www.rabbitmq.com/docs/definitions) on a schedule to copy exchanges, queues, bindings, users, and policies from the primary to the standby.
- **Automate traffic redirection.** Set up [Amazon Route 53](https://aws.amazon.com/route53/) health checks and failover routing so that producers and consumers move to the standby without a manual change.
- **Alarm on replication lag.** Configure [Amazon CloudWatch](https://aws.amazon.com/cloudwatch/) alarms on federation link status and message rates for early warning when the standby falls behind.
- **Prepare for failback.** Provision Private Networking in the reverse direction (a Resource Gateway in the primary Region that reaches the standby Region) ahead of time, so that you can re-establish federation quickly when the original primary recovers.

### Further reading

- [RabbitMQ DR and HA 101](https://www.rabbitmq.com/blog/2020/07/07/disaster-recovery-and-high-availability-101): DR patterns and trade-offs from the RabbitMQ team
- [RabbitMQ federation plugin](https://www.rabbitmq.com/docs/federated-exchanges): exchange federation documentation
- [Amazon MQ Developer Guide](https://docs.aws.amazon.com/amazon-mq/latest/developer-guide/): Amazon MQ for RabbitMQ documentation
- [Amazon MQ Private Networking](https://docs.aws.amazon.com/amazon-mq/latest/developer-guide/private-networking.html): Private Networking setup and requirements
- [Amazon VPC Lattice User Guide](https://docs.aws.amazon.com/vpc-lattice/latest/ug/): Resource Gateway and Resource Configuration documentation

## Troubleshooting

### The standby queue stays empty (Step 11)

- Confirm that the federation link on the standby is `running` (not `idle`, `error`, or `starting`).
- Confirm that `example_exchange` and the binding with routing key `1` exist on the standby. Federation doesn't create them.
- Confirm that the federation policy on the standby has **Apply to: Exchanges** and that `example_exchange` matches the policy pattern. Under **Exchanges**, the policy column shows `dr-federate-exchanges`.
- Check **Admin > Federation Status** for errors such as a TLS or authentication failure on the upstream URI.

### Open a shell on a jump host

To open a shell on a jump host, for example to run RabbitMQ API calls yourself, install the
[Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html)
for the AWS CLI and start a session with the instance ID from the state file:

```bash
grep JUMP .state/mqdr.env   # PRIMARY_JUMP and STANDBY_JUMP (default PROJECT=mqdr)
aws ssm start-session --region ap-southeast-2 --target <STANDBY_JUMP instance ID>  # standby, default Region
```

## Clean up

```bash
./cleanup.sh
```

This disassociates the resource share, deletes the private-networking stack, the
brokers, the peering connection, and the network stacks, and then removes the local
state file.

`cleanup.sh` reads the state file to find your resources. If the state file is
missing, delete the CloudFormation stacks, the brokers, and the VPC peering
connection from the AWS Management Console in both Regions.

## Security

See [CONTRIBUTING](CONTRIBUTING.md#security-issue-notifications) for more information.

## License

This library is licensed under the MIT-0 License. See the [LICENSE](LICENSE) file.
