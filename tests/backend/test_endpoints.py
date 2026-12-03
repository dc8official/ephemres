from __future__ import annotations

import asyncio
import unittest
from unittest.mock import AsyncMock, MagicMock, patch
from uuid import uuid4

from app.routers.endpoints import _bg_run_initial_discovery


class TestEndpointCreationAsync(unittest.TestCase):

    def setUp(self) -> None:
        self.loop = asyncio.new_event_loop()
        asyncio.set_event_loop(self.loop)

    def tearDown(self) -> None:
        self.loop.close()

    @patch("app.database.AsyncSessionLocal")
    @patch("app.services.baseline_route.refresh_baseline_route")
    @patch("app.services.topology.topology_manager.full_rebuild")
    def test_bg_run_initial_discovery_uses_new_session(
        self,
        mock_full_rebuild: AsyncMock,
        mock_refresh_route: AsyncMock,
        mock_session_local: MagicMock,
    ) -> None:
        # Mock independent DB session context manager
        mock_bg_db = AsyncMock()
        mock_bg_db.add = MagicMock()
        mock_session_local.return_value.__aenter__.return_value = mock_bg_db

        endpoint_id = uuid4()
        ip_address = "8.8.8.8"

        self.loop.run_until_complete(
            _bg_run_initial_discovery(endpoint_id, ip_address)
        )

        # Verify AsyncSessionLocal was instantiated
        mock_session_local.assert_called_once()

        # Verify refresh_baseline_route was called with new bg_db
        mock_refresh_route.assert_called_once_with(endpoint_id, ip_address, db=mock_bg_db, trigger="added")

        # Verify bg_db was committed
        mock_bg_db.commit.assert_called_once()

        # Verify full_rebuild was called with bg_db
        mock_full_rebuild.assert_called_once_with(mock_bg_db)

    @patch("app.database.AsyncSessionLocal")
    @patch("app.services.baseline_route.refresh_baseline_route")
    @patch("app.services.topology.topology_manager.full_rebuild")
    def test_bg_run_initial_discovery_handles_exception(
        self,
        mock_full_rebuild: AsyncMock,
        mock_refresh_route: AsyncMock,
        mock_session_local: MagicMock,
    ) -> None:
        mock_bg_db = AsyncMock()
        mock_bg_db.add = MagicMock()
        mock_session_local.return_value.__aenter__.return_value = mock_bg_db
        mock_refresh_route.side_effect = Exception("Network timeout")

        endpoint_id = uuid4()
        ip_address = "1.1.1.1"

        # Should not raise exception
        self.loop.run_until_complete(
            _bg_run_initial_discovery(endpoint_id, ip_address)
        )

        mock_refresh_route.assert_called_once()

    @patch("app.routers.endpoints.spawn")
    @patch("app.routers.endpoints.snmp_credentials.require_set", new_callable=AsyncMock)
    @patch("app.routers.endpoints.AuthRepository")
    @patch("app.routers.endpoints.EndpointRepository")
    def test_readd_soft_deleted_endpoint_sets_and_clears_snmp_credential_id(
        self,
        mock_repo_cls: MagicMock,
        mock_auth_cls: MagicMock,
        mock_require_set: AsyncMock,
        _mock_spawn: MagicMock,
    ) -> None:
        from app.routers.endpoints import CreateEndpointRequest, create_endpoint

        ep_id = uuid4()
        cred_id = uuid4()
        repo = mock_repo_cls.return_value
        repo.get_by_ip = AsyncMock(side_effect=[
            None,
            MagicMock(id=ep_id, endpoint_status="DELETED"),
            None,
            MagicMock(id=ep_id, endpoint_status="DELETED"),
        ])
        repo.restore_endpoint = AsyncMock(return_value=MagicMock(id=ep_id))
        mock_auth_cls.return_value.create_audit_log = AsyncMock()
        db = AsyncMock()

        _mock_spawn.side_effect = lambda coro, *a, **kw: coro.close()
        req_with_snmp = CreateEndpointRequest(
            ip_address="10.0.0.50", hostname="sw-restored", device_type="SWITCH",
            snmp_credential_id=cred_id,
        )
        self.loop.run_until_complete(create_endpoint(req_with_snmp, current_user={"sub": str(uuid4())}, db=db))
        mock_require_set.assert_awaited_once_with(db, cred_id)
        assert repo.restore_endpoint.call_args.kwargs["snmp_credential_id"] == cred_id

        req_without_snmp = CreateEndpointRequest(
            ip_address="10.0.0.50", hostname="sw-restored", device_type="SWITCH",
        )
        self.loop.run_until_complete(create_endpoint(req_without_snmp, current_user={"sub": str(uuid4())}, db=db))
        assert repo.restore_endpoint.call_args.kwargs["snmp_credential_id"] is None


if __name__ == "__main__":
    unittest.main()
