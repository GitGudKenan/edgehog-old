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

defmodule Edgehog.OSManagement.EstimatedEgress do
  @moduledoc """
  Estimates OTA payload egress based on payload size and operation status.

  The payload size is recorded once per OTA operation when the device
  reports download completion or a subsequent completion status.

  This is an approximation of bucket egress, not a measurement of actual
  network traffic. Partial downloads and repeated transfers within the
  same OTA operation are not accounted for.

  Operations with unknown payload sizes, including those using images
  uploaded before size tracking was introduced, are skipped.

  Recording the operation and emitting the telemetry event are not atomic,
  so a process failure between these steps may result in a missed event.
  """

  alias Edgehog.OSManagement.OTAOperation
  alias Edgehog.OSManagement.Telemetry

  require Ash.Query
  require Logger

  def record(
        %OTAOperation{
          payload_size_bytes: bytes,
          egress_recorded?: false
        } = ota_operation,
        tenant
      )
      when is_integer(bytes) and bytes >= 0 do
    if download_completed?(ota_operation) do
      record_once(ota_operation.id, tenant)
    else
      :ok
    end
  end

  def record(_ota_operation, _tenant), do: :ok

  defp download_completed?(%OTAOperation{
         status: :downloading,
         status_progress: 100
       }),
       do: true

  defp download_completed?(%OTAOperation{status: status}),
    do: status in [:deployed, :rebooting, :success]

  defp record_once(operation_id, tenant) do
    query =
      Ash.Query.filter(
        OTAOperation,
        id == ^operation_id and egress_recorded? == false
      )

    case Ash.bulk_update(query, :mark_egress_recorded, %{},
           tenant: tenant,
           strategy: [:atomic],
           return_records?: true,
           return_errors?: true
         ) do
      %Ash.BulkResult{
        status: :success,
        records: [%OTAOperation{payload_size_bytes: bytes}]
      } ->
        Telemetry.ota_payload_transferred(tenant, bytes)

      %Ash.BulkResult{status: :success, records: []} ->
        :ok

      _result ->
        Logger.warning("Failed to record estimated OTA egress for operation #{operation_id}")

        :ok
    end
  end
end
