-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
declare @n int = (select count(*) from dbo.Commande), @t datetime2 = sysdatetime();
raiserror(N'Étape 1 terminée : %d lignes', 0, 1, @n) with nowait;
select iif(datediff(second, @t, sysdatetime()) < 5, 'rapide', 'lent') as Etape1;
GO
