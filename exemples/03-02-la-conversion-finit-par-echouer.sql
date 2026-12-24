-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
insert dbo.Colis values ('ABC-1', 3);
select Suivi, Poids from dbo.Colis where Suivi = 4711;
GO
