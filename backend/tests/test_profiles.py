"""Profile registration: a display name plus a globally unique tag."""

from __future__ import annotations


def create(client, tag: str, name: str = "Max"):
    return client.post("/v1/profiles", json={"tag": tag, "name": name})


def test_profile_can_be_claimed_and_read_back(client):
    response = create(client, "max.travels", "Max")
    assert response.status_code == 201, response.text
    body = response.json()
    assert body["tag"] == "max.travels"
    assert body["name"] == "Max"

    fetched = client.get("/v1/profiles/max.travels")
    assert fetched.status_code == 200
    assert fetched.json()["name"] == "Max"


def test_tag_is_normalized_and_unique(client):
    assert create(client, "@Max.Travels", "Max").status_code == 201
    duplicate = create(client, "max.travels", "Someone else")
    assert duplicate.status_code == 409
    assert "taken" in duplicate.json()["error"]


def test_availability_reports_taken_reserved_and_invalid(client):
    free = client.get("/v1/profiles/available", params={"tag": "@Fresh.Tag"})
    assert free.status_code == 200
    assert free.json() == {"tag": "fresh.tag", "available": True, "reason": None}

    create(client, "fresh.tag", "Fresh")
    taken = client.get("/v1/profiles/available", params={"tag": "fresh.tag"})
    assert taken.json()["available"] is False
    assert taken.json()["reason"] == "taken"

    reserved = client.get("/v1/profiles/available", params={"tag": "noway"})
    assert reserved.json()["reason"] == "reserved"

    invalid = client.get("/v1/profiles/available", params={"tag": "a"})
    assert invalid.json()["available"] is False
    assert invalid.json()["reason"] == "invalid"


def test_demo_traveler_handles_are_reserved(client):
    response = create(client, "marina.p", "Marina")
    assert response.status_code == 409


def test_name_is_required_and_bounded(client):
    assert create(client, "no.name", "   ").status_code == 422
    assert create(client, "no.name", "x" * 41).status_code == 422
    assert create(client, "no.name", "  Max   Travels  ").json()["name"] == "Max Travels"


def test_profiles_survive_a_restart(client_factory):
    first = client_factory()
    assert create(first, "persistent.tag", "Persistent").status_code == 201
    second = client_factory()
    response = second.get("/v1/profiles/persistent.tag")
    assert response.status_code == 200
    assert response.json()["name"] == "Persistent"
