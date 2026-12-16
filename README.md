# Termometri

Piccola app nativa per macOS che legge i termometri Bluetooth Xiaomi
LYWSD03MMC e mostra le misure nella barra dei menu.

- Temperatura, umidità, tensione della batteria e data dell’ultima lettura.
- Ricerca dei sensori per 60 secondi, con aggiornamento ogni quarto d’ora.
- Nomi personalizzati e distinzione tra sensori interni ed esterni.
- Grafici delle ultime 24 ore, 30 giorni e 12 mesi.
- Storico locale in SQLite, conservato tra un avvio e l’altro.
- Condivisione opzionale delle letture esterne con PWSweather e Windy.com.
- Temperatura e umidità di Apple Meteo, con 12 ore di previsione, nei grafici dei
  termometri esterni (WeatherKit, opzionale).
- Collegamento a un hub IKEA DIRIGERA e regola che accende e spegne il termoventilatore
  secondo un termometro.
- Permanenze vicino al Mac e luce della stanza (sensore dei MacBook) nello storico.

L’interfaccia è in italiano. L’app usa SwiftUI, Swift Charts, Core Bluetooth,
Core Location, CryptoKit, IOKit e SQLite di macOS, senza dipendenze esterne.

## Requisiti

- macOS 13 o successivo, su un Mac con Apple Silicon. I Mac Intel non sono supportati.
- Bluetooth attivo e sensori raggiungibili dal Mac.
- Swift 6 o successivo e Command Line Tools di Xcode.
- Facoltativo, per comandare il termoventilatore: un hub IKEA DIRIGERA nella stessa rete
  e, su macOS 15 e successivi, il permesso di accesso alla rete locale.

Il protocollo è stato verificato su LYWSD03MMC con hardware B1.4 e firmware
originale 2.1.1_0159. La compatibilità con altre revisioni non è garantita.
Non serve modificare il firmware per questa configurazione. Altri modelli e lo
storico memorizzato direttamente nel sensore non sono gestiti.

## Compilazione e avvio

```sh
git clone https://github.com/maroffo/termometri.git
cd termometri
zsh build.sh
open dist/Termometri.app
```

Consenti l’accesso Bluetooth quando macOS lo richiede. Fai clic sull’icona del
termometro nella barra dei menu per vedere le letture. L’app non appare nel Dock.
Puoi trascinare `dist/Termometri.app` nella cartella Applicazioni.

Per usarla su un altro Mac con Apple Silicon, compila lì il progetto oppure copia
`dist/Termometri.app` nella sua cartella Applicazioni e aprila. Al primo avvio dovrai
consentire il Bluetooth e configurare i sensori e l’eventuale condivisione.
La firma è locale (ad hoc); l’app non è notarizzata con un certificato Developer ID.

Dopo una ricompilazione, chiudi l’eventuale versione aperta con Esci e riapri
l’app aggiornata. Non vengono installati avvii automatici né modificate le
impostazioni di sospensione del Mac.

## Letture e grafici

L’app effettua una scansione di 60 secondi all’avvio e poi a ogni quarto d’ora
dell’orologio: :00, :15, :30 e :45. Legge i sensori uno alla volta e si disconnette
dopo ciascuna lettura. Il pannello mostra l’ora del prossimo controllo. Aggiorna
avvia subito un controllo manuale, senza spostare quelli automatici. Un quarto d’ora
viene saltato se un controllo è ancora in corso o è partito meno di 7 minuti e mezzo
prima, per esempio dopo Aggiorna o all’avvio: così le letture condivise con
PWSweather e Windy.com restano distanziate; l’ora mostrata nel pannello tiene già
conto del quarto d’ora saltato. Dopo lo stop del Mac o un cambio dell’ora, il
calendario si riallinea e un controllo arretrato parte subito.

Nel pannello il sensore esterno è in evidenza e gli altri occupano una riga ciascuno.
Per ogni sensore una barra va dalla minima alla massima di oggi, con un punto sulla
misura attuale; il colore segue la temperatura reale, dal blu del gelo al rosso oltre
i 32 °C. Ora della lettura, batteria ed errori compaiono solo quando c’è un problema.
Accanto all’icona nella barra dei menu compare la temperatura del sensore esterno
in evidenza nel pannello, finché la sua misura non è vecchia.

Fai clic su un termometro nel pannello per aprirne il dettaglio: nome, posizione
(Interno o Esterno) e grafici.
Salvare un nome vuoto ripristina quello originale. Ogni sensore mantiene anche
un identificativo breve. I problemi di connessione sono indicati per sensore;
dopo 30 minuti senza aggiornamenti, la misura viene segnalata come vecchia.

| Periodo | Dati visualizzati |
| --- | --- |
| 24 ore | Singole letture |
| 30 giorni | Medie orarie, con la lettura più fredda e la più calda del periodo |
| 12 mesi | Temperatura minima e massima per giorno, medie giornaliere di umidità e batteria |

La schermata principale mostra minima e massima di oggi per ogni sensore.
Gli estremi provengono dalle letture registrate dal Mac. Nel grafico a 30 giorni
la lettura più fredda e la più calda sono segnate come punti, con giorno e ora:
sono singole letture e possono stare fuori dalla linea delle medie orarie.
Nel grafico a 12 mesi una banda va dalla minima alla massima di ogni giorno.
I giorni sono quelli del calendario locale, oggi incluso; la banda inizia dal primo
giorno intero del periodo. I giorni senza letture restano vuoti. Passa sopra la
banda per leggere minima e massima di un giorno.

I grafici mostrano temperatura, umidità e tensione della batteria, insieme al
numero di letture effettive. Le linee si interrompono durante le assenze
prolungate di letture. Lo storico inizia dai dati raccolti dall’app e recupera
le ultime misure delle versioni precedenti, se presenti, senza duplicarle.

Nei grafici delle 24 ore di temperatura e umidità, uno sfondo arancione chiaro segna
quando il termoventilatore era acceso, automaticamente o a mano: compare sul termometro
che guidava la regola in quell’accensione. L’intestazione della temperatura riassume
minuti, numero di accensioni e, se la presa misura i consumi, i kWh. I kWh mancano se
un’accensione è ancora in corso, è cominciata prima delle ultime 24 ore, non ha la
lettura del contatore all’inizio o alla fine, o se il contatore è tornato indietro. La
lettura finale manca, per esempio, dopo un cambio di presa durante l’accensione; dopo
uno stop del Mac o l’uscita da Termometri arriva al risveglio o alla riapertura, con la
regola attiva, e manca se il termoventilatore era già di nuovo acceso, se la regola lo
riaccende prima che il contatore risponda o se era passato più di un giorno. Nei 10
minuti dopo uno spegnimento i kWh possono crescere di qualche Wh, mentre arriva la
lettura finale. Sul termometro che guida la regola, senza accensioni l’intestazione dice
“Nessuna accensione con questo termometro nelle ultime 24 ore”: se la regola è stata
spostata da poco, le accensioni precedenti restano sul termometro di prima. Nei grafici,
un’accensione finisce al più tardi al primo spegnimento delle scene di sicurezza del
DIRIGERA, la durata massima attuale più 5 minuti dall’inizio o la fine della fascia
oraria: vale per un’accensione rimasta aperta nello storico e per una chiusa solo al
risveglio del Mac, dopo uno spegnimento non riuscito prima dello stop.

Il termometro scelto per il termoventilatore, anche con la regola spenta, è quello della
stanza del Mac: nei suoi grafici delle 24 ore di temperatura e umidità una striscia viola
in basso segna quando eri vicino al Mac, e sotto la temperatura compare la luce misurata
dal Mac nella stanza (vedi **Presenza e luce**).

Sui termometri esterni, con Apple Meteo attivo (Impostazioni › **Meteo**), i grafici delle
24 ore di temperatura e umidità mostrano anche i valori orari di Apple Meteo, come linea
grigia tratteggiata, e l’asse del tempo continua per 12 ore dopo adesso: una riga verticale
segna adesso, e oltre la riga la linea è una previsione. Il grafico della batteria segue
lo stesso asse, così i tre grafici restano allineati. Un’ora mancante interrompe la linea.
L’asse si allunga solo se nello storico ci sono ore di Apple Meteo dopo adesso; altrimenti i
grafici restano sulle 24 ore, con la sola linea del passato se ce n’è una.
Sotto i grafici compaiono il marchio Apple Weather e il link alle altre fonti dei dati, come
chiede Apple.

La raccolta avviene mentre il Mac è sveglio, la sessione utente è aperta e l’app
è in esecuzione. Non si recuperano le misure che il sensore potrebbe aver
registrato durante le assenze. Aprire il dettaglio, cambiare periodo e rinominare
non avviano nuove connessioni Bluetooth.

La batteria è indicata in volt, con grafico e variazione nel periodo selezionato.
Non viene convertita in una percentuale stimata o in giorni di autonomia.
L’effetto dell’intervallo di lettura sull’autonomia reale non è stato misurato.

Se un sensore non completa una lettura da almeno 30 minuti, l’ultimo controllo è
fallito e l’ultima tensione letta era sotto 2,52 V, il pannello suggerisce di
sostituire la batteria CR2032 e l’icona nella barra dei menu diventa un avviso,
finché il sensore non completa di nuovo una lettura: essere visto durante la
ricerca non basta. La soglia è il 40% della scala usata per la CR2032 dal firmware
[pvvx](https://github.com/pvvx/ATC_MiThermometer) (da 2,2 a 3,0 V): sotto questo
livello il LYWSD03MMC non garantisce connessioni affidabili. Il freddo abbassa la
tensione, quindi un sensore esterno che continua a completare le letture non fa
scattare l’avviso.

## Impostazioni

L’ingranaggio nel pannello, o `⌘,` a pannello aperto, apre le **Impostazioni**: una
finestra con una sezione per ogni servizio nella barra laterale, PWSweather, Windy.com,
Meteo, DIRIGERA, Presenza e Termoventilatore. La finestra si riapre sull’ultima sezione
vista finché l’app resta aperta. Il dettaglio di un termometro dice se è condiviso online o se comanda il
termoventilatore, e **Impostazioni…** apre la sezione che lo riguarda: Termoventilatore
se lo comanda, Windy.com se è condiviso solo lì, altrimenti PWSweather per un termometro
esterno e Termoventilatore per uno interno.

## PWSweather

La condivisione è inizialmente disattivata. Per attivarla:

1. Crea una stazione su [PWSweather](https://www.pwsweather.com/), scegliendo
   consapevolmente la posizione pubblica, e recupera la sua chiave API.
2. Nel dettaglio del termometro imposta Posizione su Esterno.
3. In Impostazioni › **PWSweather** scegli il termometro (il menu elenca solo quelli
   esterni), inserisci identificativo della stazione e chiave API, poi premi Salva e abilita.

Si condivide un solo sensore di riferimento. Sceglierne un altro e premere Salva e
abilita sostituisce il precedente. Gli invii iniziano dalla prossima nuova lettura e includono
temperatura, umidità, data UTC, identificativo della stazione e versione del software.
La temperatura viene convertita in Fahrenheit per il protocollo di invio.
Nomi personali, identificativi Bluetooth, batteria e storico locale non vengono inviati.

Non ci sono letture Bluetooth aggiuntive, invii retroattivi o tentativi automatici
ripetuti. In caso di errore si riprova con la successiva nuova lettura.
La sezione **PWSweather** delle Impostazioni (e allo stesso modo **Windy.com**) mostra
gli errori e l’ora dell’ultima ricezione confermata;
una risposta HTTP 200 da sola non viene considerata una conferma.

Disattiva condivisione annulla l’eventuale invio pendente. Impostare il sensore
come Interno disattiva automaticamente la sua condivisione. I dati già trasmessi
non possono essere ritirati annullando la richiesta. Per spostare la raccolta
su un altro Mac, verifica prima le sue letture e poi disattiva la condivisione
sul precedente, per evitare invii concorrenti alla stessa stazione.

La chiave viene salvata nel Portachiavi del Mac, con un elemento distinto per
stazione. Il campo rimane vuoto: puoi lasciare vuota la chiave per riutilizzare
quella già salvata. Disattivare la condivisione conserva la chiave per una futura
riattivazione.

L’invio usa HTTPS e una sessione senza cache, cookie o credenziali HTTP persistenti.
Il protocollo trasporta la chiave nella URL: l’app non la scrive nei log e blocca
i reindirizzamenti. Endpoint: `https://pwsupdate.pwsweather.com/api/v1/submitwx`.
L’idoneità al [piano Contributor](https://www.pwsweather.com/contributor-plan/)
e i controlli di qualità dipendono da PWSweather.

## Windy.com

1. Crea una stazione in [My Stations](https://stations.windy.com/) e scegli la
   posizione che vuoi mostrare su Windy.
2. Nel dettaglio del termometro imposta Posizione su Esterno.
3. Apri Impostazioni › **Windy.com** e scegli il termometro esterno.
4. Usa l’identificativo e la password che trovi nella scheda della stazione.
   La password della stazione è distinta dalla chiave API dell’account.
5. Premi **Salva e abilita**. L’app invia dalla prossima lettura temperatura
   in °C, umidità e orario a [Windy Stations API v2](https://stations.windy.com/api-reference).

Per pubblicare le stesse letture sui due servizi, scegli lo stesso termometro
usato per PWSweather. I due invii hanno credenziali, conferme e interruttori
separati. Windy può impiegare fino a 15 minuti per mostrare una nuova stazione
sulla mappa. Il link alla mappa è nella scheda della stazione.

## Meteo (Apple WeatherKit)

Termometri chiede ad Apple Meteo le ore da 24 ore fa a 12 ore dopo adesso, tramite
l’[API web di WeatherKit](https://developer.apple.com/documentation/weatherkitrestapi).
Serve un’iscrizione all’Apple Developer Program, che comprende 500.000 chiamate al mese
condivise da tutte le app dell’iscrizione. Nel sito Apple Developer, sezione Certificates,
Identifiers & Profiles (servono i ruoli Account Holder o Admin):

1. In **Identifiers** registra un App ID esplicito (il Bundle ID è libero: non serve
   che coincida con quello di Termometri) e, nella scheda **App Services**, spunta
   WeatherKit: spuntarlo solo in Capabilities fa rispondere Apple con l’errore
   NOT_ENABLED.
2. Sempre in **Identifiers** registra un **Services ID**. In Termometri va il suo
   identificativo (per esempio `com.esempio.termometri.meteo`), non la descrizione.
3. In **Keys** crea una chiave con WeatherKit e scarica il file `.p8`: si può scaricare
   una volta sola. Annota l’ID della chiave (10 caratteri) e il Team ID, che trovi in
   Membership details.
4. In Impostazioni › **Meteo** inserisci Team ID, Services ID e ID della chiave, premi
   **Scegli la chiave .p8…**, poi **Usa la posizione del Mac** e infine **Salva e abilita**.

La chiave privata viene controllata (deve essere una chiave P-256) e salvata nel
Portachiavi; Termometri non la scrive altrove e dopo l’importazione non legge più il file
`.p8`. Conservalo comunque in un posto sicuro: Apple non lo fa scaricare una seconda volta
e **Dimentica la chiave** cancella la copia nel Portachiavi.
Ogni richiesta porta un token firmato con la chiave, valido un’ora. La posizione viene
chiesta a Core Location solo quando premi il pulsante, la prima volta con il permesso di
macOS, e viene arrotondata a due decimali (circa un chilometro) prima di salvarla e di
inviarla ad Apple, insieme al fuso orario del Mac.

Termometri chiede il meteo all’avvio, se nell’ora in corso non l’ha già ricevuto, poi una
volta all’ora, al primo controllo dopo l’ora piena (anche al risveglio del Mac): circa 720
chiamate al mese. Se la posizione cambia mentre una richiesta è in corso, la sua risposta
viene scartata e parte subito quella per il luogo nuovo. Dopo un errore riprova al quarto d’ora
successivo. La sezione Meteo mostra l’esito dell’ultima richiesta e l’ora dell’ultimo
aggiornamento riuscito; l’errore NOT_ENABLED indica dove spuntare WeatherKit.
**Disattiva** ferma le richieste e conserva la chiave; **Dimentica la chiave** la
cancella dal Portachiavi e disattiva il meteo.

Ogni ora ricevuta viene salvata nello storico locale con temperatura, umidità,
nuvolosità, vento, pioggia, indice UV, la posizione e l’ora della richiesta; le ore salvate
prima dell’indice UV lo hanno vuoto. Una richiesta successiva
sostituisce le ore che riceve di nuovo. Un’ora scritta prima della sua fine era almeno in
parte una previsione; una scritta dopo è un valore a posteriori. Nota: il contratto dell’Apple Developer Program (allegato 8,
§1.6) consente di conservare i dati di WeatherKit solo in modo temporaneo; valuta se lo
storico locale è compatibile con il tuo uso.

## Termoventilatore (IKEA DIRIGERA)

Nelle Impostazioni, la sezione **DIRIGERA** collega Termometri a un hub IKEA
DIRIGERA nella rete di casa e permette di scegliere la presa del termoventilatore,
anche una presa Matter di altre marche già aggiunta al DIRIGERA. La sezione
**Termoventilatore** imposta la regola, descritta più sotto, che accende e spegne la
presa secondo un termometro; la sezione **Presenza** sceglie i dispositivi che dicono
se sei vicino al Mac.

1. Inserisci l’indirizzo del DIRIGERA: il nome che l’hub annuncia in rete
   (per esempio `gw2-….local`) oppure il suo indirizzo IPv4.
2. Premi **Abbina**, poi il pulsante sotto il DIRIGERA entro due minuti.
3. Scegli la presa nel menu **Presa del termoventilatore**.

La sezione **DIRIGERA** mostra lo stato della presa letto all’avvio, dopo l’abbinamento e a ogni
**Aggiorna**: accesa o spenta e, se la presa misura i consumi, la potenza assorbita, con
l’ora della lettura. Con la regola attiva lo stato segue la lettura della regola, ogni
minuto, senza la potenza: premi **Aggiorna** per vederla fino alla lettura successiva. Su macOS 15 e successivi,
al primo collegamento macOS chiede il permesso di accedere alla rete locale; se
l’hai negato, concedilo in Impostazioni di Sistema › Privacy e sicurezza › Rete
locale. La comunicazione resta in casa e non passa dal cloud IKEA.

Il DIRIGERA usa un certificato autofirmato. Durante il primo abbinamento
Termometri si fida del primo certificato che riceve, ne memorizza l’impronta e da
quel momento rifiuta qualsiasi altro certificato: il token di accesso viene inviato
solo all’hub abbinato. Abbina il DIRIGERA quando sei sulla rete di casa. Per un
controllo in più, confronta l’impronta mostrata nella sezione, a gruppi di quattro
caratteri, con quella calcolata dal Terminale:

```sh
openssl s_client -connect <indirizzo-del-DIRIGERA>:8443 </dev/null 2>/dev/null \
  | openssl x509 -outform DER | shasum -a 256 | cut -c1-64 | sed 's/.\{4\}/& /g'
```

Il comando passa dalla stessa rete dell’app: conferma che entrambi vedono lo stesso
certificato, ma non smaschera un dispositivo che nella rete si spaccia per l’hub.

Se l’hub non riconosce più Termometri, o presenta un certificato diverso da quello
abbinato, la sezione lo segnala: premi **Abbina di nuovo** e il pulsante sotto il
DIRIGERA. Il nuovo abbinamento usa l’indirizzo scritto nella sezione (all’inizio
quello abbinato) e confronta il certificato con l’impronta conservata nel
Portachiavi insieme al token. Se l’hub presenta un certificato diverso, Termometri
si ferma prima di chiedere il token e mostra le due impronte, quella abbinata e
quella presentata ora; finché non scegli, la sezione non rilegge l’hub. Accetta il
nuovo certificato solo se hai appena aggiornato o sostituito il DIRIGERA: un certificato diverso
senza un motivo può essere un altro dispositivo della rete che si spaccia per l’hub,
e il comando del Terminale non basta a escluderlo. Se dopo aver accettato compare un
terzo certificato, non accettarlo senza un motivo. La presa scelta resta; se l’hub
abbinato non la elenca più, la sezione chiede di sceglierne un’altra.

Se il DIRIGERA ha cambiato indirizzo, o l’hai sostituito con uno che ne ha un altro,
la sezione lo segnala come non raggiungibile: scrivi l’indirizzo nuovo nella sezione
e premi **Abbina di nuovo**. Lo stesso hub prosegue senza domande e tiene la presa
scelta; un hub sostituito, o un dispositivo che si spaccia per l’hub, fa comparire le
due impronte. Un hub sostituito allo stesso indirizzo si presenta direttamente con un
certificato diverso.

Se all’avvio il token non è più nel Portachiavi, la sezione mostra di nuovo il modulo
di abbinamento: abbina l’hub come la prima volta. Se sparisce o non si riesce a
leggere mentre l’app è aperta, premi prima **Dimentica il DIRIGERA**. In questi casi
non c’è un certificato con cui confrontare: come al primo abbinamento, Termometri si
fida del primo che riceve.

**Dimentica il DIRIGERA** cancella dal Mac indirizzo, impronta, presa scelta e
token; il DIRIGERA non viene avvisato e Termometri resta nell’elenco degli accessi
dell’hub.

La sezione **Presenza** permette di scegliere il tuo iPhone o Apple Watch.
Termometri ascolta il loro segnale Bluetooth senza collegarsi. Compaiono i dispositivi
Apple vicini che macOS conosce per nome, di solito quelli del tuo account, in ordine di
nome con quelli scelti in cima. Sei considerato vicino al Mac quando almeno un
dispositivo scelto ha, nell’ultimo minuto, almeno cinque segnali con una media pari o
superiore alla soglia (predefinita -62 dBm). I valori più vicini a 0 indicano un
segnale più forte: alzando la soglia devi stare più vicino al Mac. Non sei più
considerato vicino dopo un ritardo senza dispositivi scelti vicini (predefinito 10
minuti); il ritardo parte quando la media scende sotto la soglia, quindi l’assenza
arriva fino a un minuto più tardi.

Per scegliere la soglia, lascia l’iPhone o l’Apple Watch sulla scrivania per un minuto
e annota il segnale; poi lascialo un minuto nella stanza accanto, torna al Mac e leggi
il valore. Scegli un numero a metà fra i due.

Un Apple Watch in carica vicino al Mac conta come presenza. Un dispositivo che ripete
segnali Bluetooth registrati dal tuo iPhone potrebbe farti risultare vicino: per
questo la regola del termoventilatore ha comunque una durata massima. Dopo un
aggiornamento di macOS l’identificativo di un dispositivo può cambiare: se uno scelto
non si sente più e c’è un dispositivo con lo stesso nome, **Riseleziona** usa quello
nuovo. L’ascolto resta attivo finché c’è un dispositivo scelto, anche a Impostazioni
chiuse, oppure mentre è aperta la sezione Presenza; fuori da quella sezione tiene solo
i segnali dei dispositivi scelti. Senza dispositivi scelti, o con il
Bluetooth spento, la presenza è sconosciuta e per la regola conta come assenza.

### Regola

Per comandare il termoventilatore, in Impostazioni › **Termoventilatore** scegli il
termometro della stanza nel menu **Termometro che comanda il termoventilatore**, che
elenca i termometri interni; **Nessuno, regola spenta** la disattiva. La regola segue
un solo termometro: sceglierne un altro la sposta lì. Con la regola attiva,
ogni minuto Termometri legge dal DIRIGERA lo stato della presa e decide:

- accende quando la temperatura è sotto la soglia (predefinita 18 °C), tutti i giorni
  tra le 7:30 e le 20:00, con te vicino al Mac e con una misura degli ultimi 20 minuti;
- spegne quando la temperatura arriva alla soglia più l’isteresi (predefinita 19 °C),
  fuori dalla fascia, quando non sei più vicino, dopo la durata massima di
  un’accensione (predefinita 1 ora) o quando l’ultima misura ha più di 20 minuti;
- dopo uno spegnimento, anche a mano, passano almeno 10 minuti prima di riaccendere;
  per la temperatura raggiunta resta acceso almeno 10 minuti, gli altri motivi
  spengono subito.

Soglia, temperatura di spegnimento e durata massima si cambiano nella sezione
**Termoventilatore**; la fascia
oraria è fissa: tutti i giorni dalle 7:30 alle 20:00. Durante un’accensione il termometro
della regola viene letto ogni 5 minuti con un collegamento diretto, senza ricerca; i
quarti d’ora restano al controllo di tutti i termometri. Fuori da un’accensione non ci
sono letture in più, per non consumare le batterie.

Con la regola attiva, Termometri tiene sul DIRIGERA due scene di sicurezza: “Termometri:
spegne dopo … min”, che spegne la presa 5 minuti dopo la durata massima da ogni
accensione, anche fatta a mano, e “Termometri: spegne alle 20:00”. L’hub le esegue da
solo, anche con il Mac spento, in stop o fuori rete. Prima di ogni accensione Termometri
controlla che entrambe siano sul DIRIGERA: se ne manca una, la ricrea e accende solo al
controllo successivo. Le ricontrolla anche ogni 10 minuti. Le scene lasciano l’hub solo
quando la presa risulta spenta: se cambi la durata massima durante un’accensione, la
scena nuova si aggiunge e la vecchia resta fino allo spegnimento; se disattivi la regola,
le scene restano finché il termoventilatore non è spento. Termometri tocca solo le scene
il cui nome comincia con “Termometri: ”, che sono ancora scene di sicurezza e che
riguardano una presa seguita dalla regola: le tue restano, e così una scena di
Termometri rinominata nell’app IKEA, che diventa tua (Termometri ne crea un’altra). Se
una scena di Termometri cambia forma ma tiene il nome, Termometri non ne crea copie: la
sezione **Termoventilatore** chiede di cancellarla dall’app IKEA, e fino ad allora il termoventilatore resta
spento. Con la regola spenta e la presa accesa o irraggiungibile, Termometri continua a
leggerla, e a rileggere le scene, ogni minuto finché non la vede spenta, poi cancella le
scene. L’ora delle scene è quella del DIRIGERA, che deve avere lo stesso fuso orario del Mac.

Quando il Mac va in stop o si spegne, e quando Termometri si chiude, un’accensione
della regola, anche appena comandata, viene spenta, aspettando l’hub al massimo 2
secondi. Se l’hub risponde più tardi, lo spegnimento viene riconosciuto alla lettura
successiva come quello dello stop. Se non è arrivato e il termoventilatore è ancora acceso,
l’accensione della regola prosegue come prima dello stop. Se invece un’accensione appena
comandata è arrivata dopo lo spegnimento, la presa trovata accesa viene spenta di nuovo,
anche se nel frattempo hai disattivato la regola, e intanto la spegne comunque la scena
di sicurezza. Finché una lettura non conferma lo spegnimento dello stop, un’accensione a
mano può quindi essere presa per quella della regola: con l’accensione della regola
ancora aperta prosegue come quella, fino alla sua durata massima; altrimenti viene spenta
se arriva entro la durata massima più 5 minuti dallo stop, e dopo conta come accensione
a mano. Se Termometri si chiude senza riuscire a spegnerla (hub lento, chiusura
imprevista), al riavvio un’accensione della regola prosegue da dove era rimasta. Con il
termoventilatore acceso la presa scelta non si cambia; se cambi presa, la regola passa
alla nuova solo dopo aver visto spenta la vecchia. Se la vecchia non risponde, per
esempio perché è staccata dalla corrente, la regola resta su quella finché non la togli
dal DIRIGERA nell’app IKEA. Se il DIRIGERA risponde a due letture consecutive che la
presa non c’è più, l’accensione in corso viene chiusa senza comandarla: il DIRIGERA non
può più spegnerla, quindi se è accesa spegnila a mano. Se dimentichi il DIRIGERA,
l’accensione in corso viene chiusa allo stesso modo, e una appena comandata viene fermata
o annullata; se la presa è accesa, la spegne la scena di sicurezza. Le scene restano
sull’hub: cancellale dall’app IKEA.

Se accendi o spegni la presa a mano, dall’app IKEA o dal pulsante, Termometri se ne
accorge da due letture e mette la regola in pausa per 2 ore, al massimo fino alla fine
della fascia. La regola non spegne un’accensione fatta a mano, salvo il caso dello stop
appena descritto, ma la scena di sicurezza sì, dopo la durata massima più 5 minuti:
quello spegnimento non conta come intervento a mano e non rimette in pausa la regola. Il pannello del menu mostra una riga
quando il termoventilatore è acceso, dalla regola o a mano, con l’eventuale problema, e
quando la regola non riesce a funzionare, per esempio senza DIRIGERA, senza scene di sicurezza o con la
presa che non risponde.

Mentre la regola è attiva, ogni accensione, della regola o a mano, viene registrata
nello storico: inizio e fine, motivo dello spegnimento, contatore dei consumi della
presa e temperature della stanza e del sensore esterno all’inizio e alla fine. Per le
accensioni della regola il contatore all’inizio è letto prima di accendere, per quelle a
mano alla lettura che le conferma. La presa comunica all’hub gli ultimi consumi in
ritardo: dopo ogni spegnimento Termometri rilegge il contatore ogni minuto per 10
minuti, finché la presa resta spenta, e tiene il valore più alto come lettura finale. Lo
stop e l’uscita non aspettano un’altra risposta dell’hub: la lettura finale arriva alla
prima lettura della presa dopo il risveglio o la riapertura, se la presa è spenta ed è
passato meno di un giorno (se nel frattempo il termoventilatore è stato acceso e spento
a mano, quel consumo finisce nell’accensione chiusa). La lettura finale manca quando
l’accensione viene chiusa senza comandare la presa, o quando, dopo uno stop o un’uscita,
la presa è già di nuovo accesa alla rilettura o la regola la riaccende prima che il
contatore risponda. Se la presa torna accesa nei 10 minuti dopo uno spegnimento, o se
Termometri smette di leggerla (regola disattivata, nessuna presa scelta, DIRIGERA
dimenticato), la rilettura si ferma e resta il valore più alto letto fino ad allora.
Un’accensione a mano risulta iniziata alla prima lettura che la vede, fino a un minuto
dopo quella reale. Lo storico servirà a regolare soglie e durata. Termometri decide solo
mentre è aperto e il Mac è sveglio.

L’API locale del DIRIGERA non è documentata da IKEA: un aggiornamento dell’hub
può cambiarla. Richieste e risposte sono state verificate con il firmware 2.975.4.

## Presenza e luce

Termometri salva nello storico quando sei vicino al Mac e quanta luce c’è nella stanza,
per capire col tempo quanto scaldano le persone e il sole.

La presenza è quella della sezione **Presenza**: per ogni permanenza vicino al Mac
restano l’inizio, cioè quando risulti vicino (fino a un minuto dopo il tuo arrivo), e
l’ultimo momento in cui un dispositivo scelto era vicino, che diventa la fine quando
arriva l’assenza (il ritardo non viene contato). Senza dispositivi scelti non si salvano
permanenze; la luce sì. Se il Mac si spegne di colpo o l’app si chiude in modo anomalo,
la permanenza rimasta aperta finisce all’ultimo momento registrato, aggiornato ogni
minuto. Più di 5 minuti senza controlli (uno stop del Mac, l’app bloccata) interrompono la
permanenza: se dopo sei vicino ne comincia una nuova. Un avviso di spegnimento o di
uscita dall’account lascia aperta la permanenza, perché si può ancora annullare.

La luce viene dal sensore di luminosità dei MacBook, in lux, ogni 15 minuti dall’alba
al tramonto; alba e tramonto si calcolano dalla posizione di Apple Meteo, che serve anche
con il meteo disattivato: basta premere **Usa la posizione del Mac** in Impostazioni ›
**Meteo**, senza chiave né iscrizione. Il sensore misura la luce dove si trova il Mac,
lampade comprese, anche a schermo spento; con il coperchio chiuso è coperto e non si
legge. Come le altre misure, presenza e luce si registrano solo a Mac acceso (non in
stop) e con l’app aperta. macOS fornisce il valore vero solo attraverso una funzione di
IOKit non documentata da Apple, cercata per nome: se un aggiornamento la toglie o la
cambia, Termometri smette di salvare la luce e lo dice sotto il grafico, e il resto
continua a funzionare. Su un Mac senza sensore la luce non si salva.

Permanenze e luce non appartengono a un termometro: si vedono nel dettaglio del
termometro scelto in Impostazioni › **Termoventilatore**, che richiede il DIRIGERA
abbinato e una presa. Senza, vengono salvate lo stesso ma nessun grafico le mostra, e
neanche la riga sullo stato del sensore; scegliendo un altro termometro si spostano con
la scelta. Con la regola spenta restano sull’ultimo termometro scelto, anche se il menu
mostra Nessuno.

## Dati locali

Le ultime misure, i nomi, la posizione Interno/Esterno e la configurazione
PWSweather priva della chiave API si trovano nelle preferenze `local.max.Termometri`.
La chiave resta nel servizio Portachiavi `local.max.Termometri.pwsweather`.
Questi identificativi sono mantenuti per compatibilità con i dati già salvati.

Per il DIRIGERA, il token di accesso è nel servizio Portachiavi
`local.max.Termometri.dirigera`, insieme all’indirizzo e all’impronta del certificato
a cui appartiene: Termometri manda il token solo a quell’indirizzo e solo se l’hub
presenta quel certificato. Senza questo elemento il DIRIGERA risulta non abbinato.
Le preferenze, alla voce `dirigera.v1`, tengono la presa scelta e una copia di
indirizzo e impronta da mostrare, riallineata al Portachiavi a ogni avvio.
Alla voce `presence.v1` ci sono identificativi e nomi dei dispositivi scelti per la
presenza, la soglia e il ritardo; i segnali non vengono salvati, le permanenze vicino al
Mac sì, nello storico. Alla voce
`heaterRule.v1` ci sono le impostazioni della regola e alla voce `heaterRuleState.v1`
il suo stato: la presa seguita, le prese seguite finora (Termometri cancella solo le
scene di queste), l’accensione in corso della regola o a mano con il ritardo della sua
scena di sicurezza, l’ultimo comando, un eventuale spegnimento in attesa di conferma e
l’eventuale pausa.

Per Apple Meteo, la chiave privata è nel servizio Portachiavi
`local.max.Termometri.weatherkit`; alla voce `weatherkit.v1` delle preferenze ci sono
Team ID, Services ID, ID della chiave, la posizione arrotondata, se il meteo è attivo e
l’ora dell’ultimo aggiornamento riuscito.

Tutte le letture storiche, le accensioni del termoventilatore (tabella
`heater_sessions`), le ore di Apple Meteo (tabella `weather_hours`), le permanenze vicino
al Mac (tabella `presence_intervals`) e la luce della stanza (tabella `light_readings`)
sono conservate, senza cancellazioni automatiche e senza essere inviate, in:

```text
~/Library/Application Support/Termometri/history.sqlite
```

SQLite può creare anche `history.sqlite-wal` e `history.sqlite-shm`.
Per un backup manuale, chiudi l’app e copia la cartella Termometri completa.
Un errore nell’apertura o nel salvataggio viene segnalato nel pannello;
il database esistente non viene sostituito o cancellato.

## Test

```sh
zsh test.sh
```

Lo script compila l’app, esegue i test, controlla Info.plist e verifica la firma locale.
I test coprono decodifica, intervalli di lettura, coda dei sensori, nomi, migrazione,
persistenza SQLite, confini delle date, medie, estremi, vuoti nei grafici, regole del pannello,
condivisione PWSweather (con il termometro proposto nel menu), sezioni delle Impostazioni
(ordine e sezione aperta dal dettaglio di un termometro), Apple Meteo (token firmato,
richiesta, risposte ed errori, orari delle richieste, ore nello storico, asse del tempo
con la previsione, chiave nel Portachiavi, posizione), collegamento al DIRIGERA (PKCE, richieste, impronta del certificato,
abbinamento, scelta della presa, comandi alla presa, scene di sicurezza), presenza (media del
segnale, soglia, ritardo di assenza, scelta dei dispositivi), registro della stanza
(permanenze, luce dall’alba al tramonto, coperchio chiuso, sensore assente, riavvio,
avviso di spegnimento, stop del Mac, scritture ripetute dopo un errore), altezza del sole,
tratti del grafico della luce, migrazione dello storico con due aperture contemporanee,
regola del termoventilatore (tabella di decisione, sessioni nello storico, sfondo e
riepilogo delle accensioni nei grafici) e automazione (scene prima di accendere, comandi falliti, ripresa dopo un riavvio,
interventi a mano, stop e uscita, menu del termometro).
Le richieste HTTP dei test vengono intercettate localmente con URLProtocol;
il Portachiavi e le preferenze sono sostituiti in memoria; i test della presenza ricevono
avvistamenti finti, senza Bluetooth; quelli del registro della stanza una presenza, un
sensore di luce e un orologio finti;
quelli dell’automazione usano un DIRIGERA finto e uno storico in un file temporaneo,
quelli di Apple Meteo un client WeatherKit finto e chiavi create sul momento.
I test non inviano dati reali, non leggono né modificano il Portachiavi del Mac e
non simulano una lettura Bluetooth riuscita.
Non sono richiesti XCTest o pacchetti esterni.

In alternativa, `make check` esegue lo stesso script e `git diff --check`.
`make test-e2e` ricompila l’app e ne controlla architettura arm64, Info.plist
e firma, senza avviarla.

Per verificare l’hardware, chiudi l’app Xiaomi, apri Termometri e attendi 60 secondi.
Confronta sensori e misure con i display fisici. Controlla anche il messaggio
con Bluetooth spento e la ripresa della ricerca dopo la riaccensione.
Un invio reale a PWSweather richiede una stazione, una chiave valida e attivazione
esplicita nell’app. Per verificare Apple Meteo, confronta la temperatura di adesso nel
grafico del termometro esterno con quella dell’app Meteo per lo stesso luogo.
Per verificare il DIRIGERA, abbina l’hub, scegli la presa e confronta stato e potenza
con l’app IKEA Home smart; controlla anche l’impronta del certificato con il comando
riportato più sopra, nel capitolo Termoventilatore (IKEA DIRIGERA). Per provare la regola senza aspettare il freddo, alza la
soglia sopra la temperatura della stanza: entro due minuti la presa si accende e le due
scene “Termometri: …” compaiono nell’app IKEA; riporta poi la soglia al valore di prima.

## Riferimenti

- [MenuBarExtra](https://developer.apple.com/documentation/swiftui/menubarextra)
- [Core Bluetooth](https://developer.apple.com/documentation/corebluetooth)
- [Protocollo LYWSD03MMC](https://github.com/JsBergbau/MiTemperature2)
- [Protocollo PWSweather](https://github.com/barneyonline/pwsweatherupload/blob/main/PWSweather-API_string_2020.txt)
- [API locale del DIRIGERA (Leggin/dirigera)](https://github.com/Leggin/dirigera)
- [API locale del DIRIGERA (lpgera/dirigera)](https://github.com/lpgera/dirigera)

## Licenza

[MIT](LICENSE), copyright 2026 maroffo.
