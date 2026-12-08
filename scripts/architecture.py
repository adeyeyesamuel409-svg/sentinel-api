"""Generate the Phase 6 AWS architecture diagram (PNG + SVG).

Run from the repo root:  python scripts/architecture.py
Requires: pip install diagrams  +  Graphviz (winget install Graphviz.Graphviz)
"""

from pathlib import Path

from diagrams import Cluster, Diagram, Edge
from diagrams.aws.compute import EC2ContainerRegistry, Fargate
from diagrams.aws.database import RDSPostgresqlInstance
from diagrams.aws.integration import SimpleNotificationServiceSns
from diagrams.aws.management import (
    Cloudwatch,
    CloudwatchAlarm,
    CloudwatchLogs,
    SystemsManagerParameterStore,
)
from diagrams.aws.network import (
    ElbApplicationLoadBalancer,
    InternetGateway,
    PrivateSubnet,
    PublicSubnet,
    VPC,
)
from diagrams.aws.general import Client

OUT_DIR = Path("docs/images")
OUT_DIR.mkdir(parents=True, exist_ok=True)

FONT = "Segoe UI"
DARK = "#232F3E"       # AWS squid ink
BLUE = "#147EBA"       # AWS blue
MUTED = "#5A6B7B"

graph_attr = {
    "fontsize": "13",
    "fontname": FONT,
    "bgcolor": "white",
    "splines": "spline",
    "nodesep": "0.55",
    "ranksep": "0.85",
    "pad": "0.35",
    "dpi": "150",
    "label": "sentinel-api  ·  Phase 6  ·  AWS us-east-1",
    "labelloc": "t",
    "labeljust": "l",
    "fontcolor": DARK,
}

node_attr = {"fontname": FONT, "fontsize": "11", "fontcolor": DARK}
edge_attr = {"fontname": FONT, "fontsize": "10", "fontcolor": MUTED}

cluster_aws = {
    "graph_attr": {
        "bgcolor": "#F7F9FB",
        "style": "rounded",
        "color": DARK,
        "penwidth": "1.6",
        "fontname": FONT,
        "fontsize": "13",
        "fontcolor": DARK,
        "labeljust": "l",
    }
}

cluster_vpc = {
    "graph_attr": {
        "bgcolor": "#EEF3F8",
        "style": "rounded,dashed",
        "color": BLUE,
        "fontname": FONT,
        "fontsize": "12",
        "fontcolor": BLUE,
        "labeljust": "l",
    }
}

cluster_subnet = {
    "graph_attr": {
        "style": "rounded",
        "fontname": FONT,
        "fontsize": "11",
        "labeljust": "l",
    }
}


def dashed(label: str) -> Edge:
    return Edge(label=label, style="dashed", color=MUTED, fontcolor=MUTED)


with Diagram(
    "Sentinel API - AWS Architecture",
    show=False,
    filename=str(OUT_DIR / "aws-architecture"),
    outformat=["png", "svg"],
    direction="LR",
    graph_attr=graph_attr,
    node_attr=node_attr,
    edge_attr=edge_attr,
):
    client = Client("Client")

    with Cluster("AWS Cloud", **cluster_aws):
        igw = InternetGateway("Internet Gateway")

        with Cluster(
            "VPC  10.10.0.0/16  (dedicated)", **cluster_vpc
        ):
            with Cluster("Public subnets  ·  2 AZs", **cluster_subnet):
                alb = ElbApplicationLoadBalancer("Application Load Balancer")
                tasks = [
                    Fargate("Fargate task 1a"),
                    Fargate("Fargate task 1b"),
                ]

            with Cluster("Private subnets  ·  DB not public", **cluster_subnet):
                rds = RDSPostgresqlInstance("RDS PostgreSQL 16\n(db.t4g.micro)")

        ecr = EC2ContainerRegistry("ECR\nimmutable tags")
        ssm = SystemsManagerParameterStore("SSM Parameter Store\nSecureString x4")
        logs = CloudwatchLogs("CloudWatch Logs\n/aws/ecs/sentinel-api")
        metrics = Cloudwatch("CloudWatch\nContainer Insights")
        alarms = CloudwatchAlarm("5 CloudWatch Alarms\nOK state")
        sns = SimpleNotificationServiceSns("SNS topic\nnotifications")

    # --- main request path (solid) ---
    # Labels only on the first edge of each fan-out: with a task list,
    # `alb >> Edge(...) >> tasks` would repeat the label once per task.
    client >> Edge(label=" HTTP :80 ") >> igw
    igw >> alb
    alb >> Edge(label=" :8000  ·  health check /ready ") >> tasks[0]
    alb >> tasks[1]
    tasks[0] >> Edge(label=" :5432  ·  private ") >> rds
    tasks[1] >> rds

    # --- control-plane flows (dashed) ---
    ecr >> dashed(" docker push / pull ") >> tasks[0]
    ecr >> tasks[1]
    ssm >> dashed(" secrets at start ") >> tasks[0]
    ssm >> tasks[1]
    tasks[0] >> dashed(" JSON logs ") >> logs
    tasks[1] >> logs
    tasks[0] >> Edge(
        label=" metrics ", style="dashed", color=MUTED, fontcolor=MUTED
    ) >> metrics
    tasks[1] >> metrics
    metrics >> dashed(" thresholds ") >> alarms
    alarms >> dashed(" notify ") >> sns

print(f"wrote {OUT_DIR / 'aws-architecture'}.png and .svg")
