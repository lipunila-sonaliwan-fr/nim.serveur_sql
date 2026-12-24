-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
begin tran;
update dbo.Client set Ville = 'Brest' where ClientId in (11, 12, 13);
select @@rowcount as Modifiees;
select ClientId, Ville from dbo.Client where ClientId in (11, 12, 13);
rollback;     -- ou commit, une fois le résultat vérifié
GO
