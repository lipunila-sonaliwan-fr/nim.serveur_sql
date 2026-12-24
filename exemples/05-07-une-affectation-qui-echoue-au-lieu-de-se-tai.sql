-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
declare @v int;
set @v = (select CommandeId from dbo.Commande where ClientId = 101);
GO
