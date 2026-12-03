from check_e2e_pins import REGISTRY_FILE_REL, find_pin, pin_changed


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

    assert find_pin(base_registry, "api", current_pin["name"]) == base_registry[
        "suites"
    ]["api"]["pins"][0]


def test_registry_selector_change_triggers_baseline_comparison():
    pin = {
        "name": "platform-api-image-tag",
        "source": {"file": "argocd/config/regional-cluster/seaplane-api/values.yaml"},
    }

    assert pin_changed(pin, {REGISTRY_FILE_REL})
