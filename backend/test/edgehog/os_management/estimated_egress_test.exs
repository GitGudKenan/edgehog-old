#
# This file is part of Edgehog.
#
# Copyright 2026 SECO Mind Srl
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#    http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# SPDX-License-Identifier: Apache-2.0
#

defmodule Edgehog.OSManagement.EstimatedEgressTest do
  use Edgehog.DataCase, async: false

  import Edgehog.BaseImagesFixtures
  import Edgehog.DevicesFixtures
  import Edgehog.TenantsFixtures

  alias Edgehog.Astarte.Device.OTARequest
  alias Edgehog.OSManagement
  alias Edgehog.OSManagement.EstimatedEgress
  alias Edgehog.OSManagement.PromExPlugin
  alias Edgehog.Triggers.IncomingData.Handlers.OTAEvent

  setup do
    tenant = tenant_fixture()
    device = device_fixture(tenant: tenant)

    [metrics] = PromExPlugin.event_metrics([])

    start_supervised!(
      {TelemetryMetricsPrometheus.Core,
       name: :estimated_egress_test,
       metrics: metrics.metrics,
       require_seconds: false,
       start_async: false}
    )

    %{tenant: tenant, device: device}
  end

  test "records completed downloads only once", %{
    tenant: tenant,
    device: device
  } do
    operation = create_operation(tenant, device, 500)

    assert {:ok, _} =
             report_status(operation, tenant, "Downloading", 50)

    refute scrape() =~ ~s(tenant_slug="#{tenant.slug}")

    assert {:ok, _} =
             report_status(operation, tenant, "Downloading", 100)

    assert_bytes(tenant, 500)

    assert {:ok, _} =
             report_status(operation, tenant, "Deployed", 100)

    assert {:ok, _} =
             report_status(operation, tenant, "Success", 100)

    assert_bytes(tenant, 500)

    recorded =
      OSManagement.fetch_ota_operation!(operation.id, tenant: tenant)

    assert recorded.egress_recorded?
  end

  test "does not record incomplete failed downloads", %{
    tenant: tenant,
    device: device
  } do
    operation = create_operation(tenant, device, 500)

    assert {:ok, _} =
             report_status(operation, tenant, "Downloading", 40)

    assert {:ok, _} =
             report_status(operation, tenant, "Failure", 40)

    refute scrape() =~ ~s(tenant_slug="#{tenant.slug}")
  end

  test "does not record operations with unknown payload size", %{
    tenant: tenant,
    device: device
  } do
    operation = create_operation(tenant, device, nil)

    assert {:ok, _} =
             report_status(operation, tenant, "Success", 100)

    refute scrape() =~ ~s(tenant_slug="#{tenant.slug}")
  end

  test "does not count the same operation twice using stale records", %{
    tenant: tenant,
    device: device
  } do
    operation = create_operation(tenant, device, 500)

    operation =
      OSManagement.update_ota_operation_status!(operation, :deployed)

    refute operation.egress_recorded?

    assert :ok = EstimatedEgress.record(operation, tenant)
    assert :ok = EstimatedEgress.record(operation, tenant)

    assert_bytes(tenant, 500)
  end

  test "does not count the same operation twice from concurrent processes", %{
    tenant: tenant,
    device: device
  } do
    operation = create_operation(tenant, device, 500)

    operation =
      OSManagement.update_ota_operation_status!(operation, :deployed)

    refute operation.egress_recorded?

    tasks =
      for _ <- 1..10 do
        Task.async(fn ->
          EstimatedEgress.record(operation, tenant)
        end)
      end

    assert Task.await_many(tasks) == List.duplicate(:ok, 10)

    assert_bytes(tenant, 500)

    recorded =
      OSManagement.fetch_ota_operation!(operation.id, tenant: tenant)

    assert recorded.egress_recorded?
  end

  defp create_operation(tenant, device, bytes) do
    base_image = base_image_fixture(tenant: tenant)

    expect(OTARequest.V1, :update, fn _client, _device_id, _uuid, _url ->
      :ok
    end)

    OSManagement.create_managed_ota_operation!(
      %{
        device_id: device.id,
        base_image_url: base_image.url,
        payload_size_bytes: bytes
      },
      tenant: tenant
    )
  end

  defp report_status(operation, tenant, status, progress) do
    event = %{
      value: %{
        "requestUUID" => operation.id,
        "status" => status,
        "statusProgress" => progress
      }
    }

    OTAEvent.handle_event(event, [], %{tenant: tenant})
  end

  defp scrape do
    TelemetryMetricsPrometheus.Core.scrape(:estimated_egress_test)
  end

  defp assert_bytes(tenant, bytes) do
    lines = String.split(scrape(), "\n")

    assert ~s(edgehog_os_management_ota_payload_estimated_egress_bytes_total{tenant_slug="#{tenant.slug}"} #{bytes}) in lines
  end
end
