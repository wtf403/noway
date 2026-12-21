"""App-facing API contract versions.

The iOS app and this backend deploy independently: a user can still run an app
build from before a backend upgrade. Every app-facing JSON response is
therefore rendered for the contract version the client asks for, so older
versions keep working after the backend moves on.

The contract version is the wire-envelope version only. Media manifests keep
their own ``version`` field (depth/splat v1); they are separate documents.
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any, Optional

from fastapi import Request

from .models import Job, Profile, ProfileAvailability, Scene, Share, TrashEntry

CONTRACT_HEADER = "X-Noway-Contract-Version"

#: Versions this backend can still render, oldest first. Removing a version
#: retires it: clients that ask for it (or older) get HTTP 410.
SUPPORTED_VERSIONS: tuple[int, ...] = (1, 2)

#: What a client from before versioning speaks: no header means v1.
LEGACY_VERSION = 1

#: Paths that carry the versioned JSON contract. Media is binary, the landing
#: page is HTML, and the worker API is rolled out with the backend itself.
_UNVERSIONED_PREFIXES = (
    "/v1/worker/",
    "/media/",
    "/results/",
    "/assets/",
    "/admin",
)
_UNVERSIONED_EXACT = ("/", "/health")


class ContractError(ValueError):
    """The requested contract version cannot be served; `status` is the HTTP code."""

    def __init__(self, message: str, status: int = 400) -> None:
        super().__init__(message)
        self.status = status


@dataclass(frozen=True)
class Contract:
    #: Version the client asked for; None when it sent no header.
    requested: Optional[int]
    #: Version this response follows.
    served: int

    @property
    def latest(self) -> int:
        return SUPPORTED_VERSIONS[-1]

    @property
    def is_legacy(self) -> bool:
        return self.served < self.latest


def is_versioned_path(path: str) -> bool:
    if path in _UNVERSIONED_EXACT:
        return False
    return not path.startswith(_UNVERSIONED_PREFIXES)


def _serve(requested: int) -> int:
    candidates = [version for version in SUPPORTED_VERSIONS if version <= requested]
    if not candidates:
        supported = ", ".join(str(version) for version in SUPPORTED_VERSIONS)
        raise ContractError(
            f"Contract version {requested} is no longer supported "
            f"(supported: {supported}); update the app",
            status=410,
        )
    return candidates[-1]


def negotiate(raw: Optional[str]) -> Contract:
    """Pick the version to serve for one request.

    A request above the latest known version is served the latest: deployments
    are staggered, so a newer app can meet an older backend and an older app a
    newer backend. The response header reports what was actually served.
    """
    if raw is None or not raw.strip():
        return Contract(requested=None, served=_serve(LEGACY_VERSION))
    try:
        requested = int(raw.strip())
    except ValueError as exc:
        raise ContractError(
            f"{CONTRACT_HEADER} must be an integer, got {raw!r}"
        ) from exc
    if requested < 1:
        raise ContractError(
            f"{CONTRACT_HEADER} must be a positive integer, got {requested}"
        )
    return Contract(requested=requested, served=_serve(requested))


def contract_of(request: Request) -> Contract:
    """The negotiated contract of this request; v1 on unversioned paths."""
    contract = getattr(request.state, "contract", None)
    if contract is None:
        return Contract(requested=None, served=LEGACY_VERSION)
    return contract


# -- per-version rendering ------------------------------------------------
# v2 adds explicit metadata only: no v1 field was renamed or removed, so a v2
# payload is a superset of v1. v1 renderers are frozen; new fields must be
# gated here or they leak into old clients.


def _stamp(data: dict[str, Any], contract: Contract) -> dict[str, Any]:
    if contract.served >= 2:
        data["contract_version"] = contract.served
    return data


def scene_payload(scene: Scene, contract: Contract) -> dict[str, Any]:
    data = scene.model_dump()
    if contract.served < 2:
        # v1 predates the field: an old app must see the exact old shape.
        data.pop("first_frame_description", None)
    return _stamp(data, contract)


def job_payload(job: Job, contract: Contract) -> dict[str, Any]:
    data = job.model_dump(exclude={"scene"})
    data["scene"] = scene_payload(job.scene, contract) if job.scene is not None else None
    return _stamp(data, contract)


def jobs_payload(jobs: list[Job], contract: Contract) -> dict[str, Any]:
    data: dict[str, Any] = {"jobs": [job_payload(job, contract) for job in jobs]}
    return _stamp(data, contract)


def share_payload(share: Share, contract: Contract) -> dict[str, Any]:
    data = share.model_dump(exclude={"scene"})
    data["scene"] = scene_payload(share.scene, contract)
    return _stamp(data, contract)


def profile_payload(profile: Profile, contract: Contract) -> dict[str, Any]:
    return _stamp(profile.model_dump(), contract)


def availability_payload(
    availability: ProfileAvailability, contract: Contract
) -> dict[str, Any]:
    return _stamp(availability.model_dump(), contract)


def scenes_payload(scenes: list[Scene], contract: Contract) -> dict[str, Any]:
    data: dict[str, Any] = {
        "scenes": [scene_payload(scene, contract) for scene in scenes]
    }
    return _stamp(data, contract)


def trash_entry_payload(entry: TrashEntry, contract: Contract) -> dict[str, Any]:
    data = entry.model_dump(exclude={"job"})
    data["job"] = job_payload(entry.job, contract)
    return _stamp(data, contract)


def trash_payload(
    entries: list[tuple[Job, str, str, int]], contract: Contract
) -> dict[str, Any]:
    data: dict[str, Any] = {
        "entries": [
            trash_entry_payload(
                TrashEntry(job=job, deleted_at=deleted_at,
                           restore_deadline=deadline, days_left=days_left),
                contract,
            )
            for job, deleted_at, deadline, days_left in entries
        ]
    }
    return _stamp(data, contract)


def feed_payload(
    scenes: list[Scene], next_cursor: Optional[str], contract: Contract
) -> dict[str, Any]:
    data: dict[str, Any] = {
        "scenes": [scene_payload(scene, contract) for scene in scenes],
        "next_cursor": next_cursor,
    }
    return _stamp(data, contract)


def meta_payload(base: dict[str, Any], contract: Contract) -> dict[str, Any]:
    data = dict(base)
    if contract.served >= 2:
        data["contract"] = {
            "requested": contract.requested,
            "served": contract.served,
            "latest": contract.latest,
            "supported": list(SUPPORTED_VERSIONS),
        }
    return _stamp(data, contract)


def error_payload(
    message: str, status: int, contract: Optional[Contract] = None
) -> dict[str, Any]:
    data: dict[str, Any] = {"error": message, "status": status}
    if contract is not None and contract.served >= 2:
        data["contract_version"] = contract.served
    return data


def negotiation_error_payload(error: ContractError) -> dict[str, Any]:
    return {
        "error": str(error),
        "status": error.status,
        "supported_versions": list(SUPPORTED_VERSIONS),
        "latest_contract_version": SUPPORTED_VERSIONS[-1],
    }
