import check_e2e_pins as pins


def test_baseline_selector_is_loaded_by_logical_pin_name():
    base_registry = {
        "suites": {
            "api": {
                "pins": [
                    {
                        "name": "platform-api-image-tag",
                        "source": {
                            "file": "argocd/config/regional-cluster/platform-api/values.yaml",
                            "key": "seaplane-api.app.image.tag",
                        },
                    }
                ]
            }
        }
    }
    current_pin = {
        "name": "platform-api-image-tag",
        "source": {
            "file": "argocd/config/regional-cluster/seaplane-api/values.yaml",
            "key": "seaplane-api.app.image.tag",
        },
    }

    assert pins.find_pin(base_registry, "api", current_pin["name"]) == base_registry[
        "suites"
    ]["api"]["pins"][0]


def test_registry_selector_change_triggers_baseline_comparison():
    pin = {
        "name": "platform-api-image-tag",
        "source": {"file": "argocd/config/regional-cluster/seaplane-api/values.yaml"},
    }

    assert pins.pin_changed(pin, {pins.REGISTRY_FILE_REL})


def test_custom_registry_path_is_used_for_base_lookup(monkeypatch):
    calls = []

    def fake_run(command, cwd=None, check=True):
        calls.append(command)
        return "suites: {}"

    monkeypatch.setattr(pins, "run", fake_run)
    pins.load_registry_at("base-sha", "ci/e2e-hooks/custom-registry.yaml")

    assert calls == [[
        "git",
        "show",
        "base-sha:ci/e2e-hooks/custom-registry.yaml",
    ]]


def test_default_registry_path_is_used_for_base_lookup(monkeypatch):
    calls = []

    def fake_run(command, cwd=None, check=True):
        calls.append(command)
        return "suites: {}"

    monkeypatch.setattr(pins, "run", fake_run)
    pins.load_registry_at("base-sha")

    assert calls == [["git", "show", f"base-sha:{pins.REGISTRY_FILE_REL}"]]


def test_custom_registry_selector_changes_are_detected():
    pin = {"name": "example", "source": {"file": "argocd/custom/values.yaml"}}

    assert pins.pin_changed(
        pin,
        {"ci/e2e-hooks/custom-registry.yaml"},
        "ci/e2e-hooks/custom-registry.yaml",
    )
