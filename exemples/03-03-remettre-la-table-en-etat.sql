-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
delete dbo.Colis where Suivi = 'ABC-1';
GO
